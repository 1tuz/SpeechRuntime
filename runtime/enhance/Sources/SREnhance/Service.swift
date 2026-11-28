import FluidAudio
import Foundation
import SREnhanceCore

/// The sidecar service: owns the loaded LocalVQE model and the open
/// enhancement streams, and answers one wire operation per call.
actor Service {

    private let maxOneShotSamples = 16_000 * 600
    private let maxPushSamples = 16_000 * 60
    private static let maxStreams = 64
    private static let sampleRate = 16_000

    private var manager: LocalVqeManager?
    private var loadedPath: String?
    private var streams: [String: LocalVqeStream] = [:]

    private struct OpError: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    /// Runs one operation and returns the `ok` payload of the reply.
    /// Operation failures throw; the caller turns them into `error` replies.
    func handle(_ request: Request) async throws -> [String: Any] {
        switch request.op {
        case .ping:
            return ping()
        case .load:
            return try await load(request)
        case .enhance:
            return try await enhance(request)
        case .streamOpen:
            return try await streamOpen(request)
        case .streamAudio:
            return try await streamAudio(request)
        case .streamFlush:
            return try await streamFlush(request)
        case .streamClose:
            return try streamClose(request)
        case .unload:
            return unload()
        case .stats:
            return stats()
        }
    }

    // MARK: - Operations

    private func ping() -> [String: Any] {
        ["pong": true, "loaded": manager != nil, "streams": streams.count, "engine": engineValue]
    }

    private func load(_ request: Request) async throws -> [String: Any] {
        guard let path = request.path else {
            throw OpError(message: "load requires a 'path' field")
        }
        guard path.hasPrefix("/") else {
            throw OpError(message: "load path must be absolute")
        }
        guard path.hasSuffix(".mlmodelc") else {
            throw OpError(message: "load path must end with '.mlmodelc'")
        }
        let bundleURL = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        do {
            try LocalVqeBundle.verify(bundle: bundleURL)
        } catch {
            throw OpError(message: "LocalVQE bundle verification failed: \(describe(error))")
        }

        let bundlePath = bundleURL.path
        if manager != nil, loadedPath == bundlePath {
            return ["loaded": true, "reused": true, "engine": LocalVqeBundle.engine]
        }

        // A different bundle (or nothing loaded): drop the old engine and
        // every stream derived from it before loading.
        unloadAll()

        // `LocalVqeManager(config:modelDirectory:)` expects the directory
        // that CONTAINS `<stem>-<chunk>.mlmodelc`, i.e. the bundle's parent.
        let directory = bundleURL.deletingLastPathComponent()
        let config = LocalVqeConfig(variant: .v13, chunk: .realtime16ms, computeUnits: .cpuOnly)
        let started = ContinuousClock.now
        let loadedManager = try await Task.detached(priority: .userInitiated) {
            try LocalVqeManager(config: config, modelDirectory: directory)
        }.value
        let loadMs = milliseconds(started.duration(to: .now))

        manager = loadedManager
        loadedPath = bundlePath
        return [
            "loaded": true,
            "reused": false,
            "engine": LocalVqeBundle.engine,
            "load_ms": loadMs,
        ]
    }

    private func enhance(_ request: Request) async throws -> [String: Any] {
        let manager = try requireManager()
        let mic = try decodeAudio(request.pcm, field: "pcm", limit: maxOneShotSamples, limitMs: 600_000)
        let reference = try decodeReference(request.reference, matching: mic)
        let started = ContinuousClock.now
        let output = try await manager.process(mic: mic, reference: reference)
        let inferenceMs = milliseconds(started.duration(to: .now))
        guard output.count == mic.count else {
            throw OpError(message: "enhancement returned \(output.count) samples; expected \(mic.count)")
        }
        guard output.allSatisfy({ $0.isFinite }) else {
            throw OpError(message: "enhancement output contains non-finite samples")
        }
        return [
            "samples": PcmCodec.encode(output),
            "inference_ms": inferenceMs,
            "audio_ms": mic.count * 1000 / Self.sampleRate,
        ]
    }

    private func streamOpen(_ request: Request) async throws -> [String: Any] {
        guard let id = request.stream, Self.isValidStreamId(id) else {
            throw OpError(message: "invalid stream id")
        }
        guard streams[id] == nil else {
            throw OpError(message: "stream already open")
        }
        guard streams.count < Self.maxStreams else {
            throw OpError(message: "too many enhancement streams")
        }
        let manager = try requireManager()
        let stream = try await manager.makeStream()
        streams[id] = stream
        return ["stream": id]
    }

    private func streamAudio(_ request: Request) async throws -> [String: Any] {
        guard let id = request.stream, let stream = streams[id] else {
            throw OpError(message: "unknown stream")
        }
        let mic = try decodeAudio(request.pcm, field: "pcm", limit: maxPushSamples, limitMs: 60_000)
        let reference = try decodeReference(request.reference, matching: mic)
        do {
            let started = ContinuousClock.now
            let output = try await stream.enhance(mic: mic, reference: reference)
            let inferenceMs = milliseconds(started.duration(to: .now))
            return ["stream": id, "samples": PcmCodec.encode(output), "inference_ms": inferenceMs]
        } catch {
            // Inference failed or was cancelled: the clip state is unusable,
            // so the stream must not be reused.
            streams[id] = nil
            throw error
        }
    }

    private func streamFlush(_ request: Request) async throws -> [String: Any] {
        guard let id = request.stream, let stream = streams[id] else {
            throw OpError(message: "unknown stream")
        }
        do {
            let tail = try await stream.flush()
            streams[id] = nil
            return ["stream": id, "samples": PcmCodec.encode(tail)]
        } catch {
            streams[id] = nil
            throw error
        }
    }

    private func streamClose(_ request: Request) throws -> [String: Any] {
        guard let id = request.stream else {
            throw OpError(message: "stream_close requires a 'stream' field")
        }
        // Closing an unknown stream is not an error.
        streams[id] = nil
        return ["stream": id, "closed": true]
    }

    private func unload() -> [String: Any] {
        unloadAll()
        return ["loaded": false]
    }

    private func stats() -> [String: Any] {
        ["loaded": manager != nil, "streams": streams.count, "engine": engineValue]
    }

    // MARK: - Helpers

    private var engineValue: Any {
        manager == nil ? NSNull() : LocalVqeBundle.engine
    }

    private func requireManager() throws -> LocalVqeManager {
        guard let manager else {
            throw OpError(message: "model is not loaded")
        }
        return manager
    }

    private func unloadAll() {
        manager = nil
        loadedPath = nil
        streams.removeAll()
    }

    /// Stream ids are 1...128 characters from [A-Za-z0-9_-].
    private static func isValidStreamId(_ id: String) -> Bool {
        guard (1...128).contains(id.count) else { return false }
        return id.allSatisfy { character in
            ("a"..."z").contains(character)
                || ("A"..."Z").contains(character)
                || ("0"..."9").contains(character)
                || character == "_" || character == "-"
        }
    }

    private func decodeAudio(_ base64: String?, field: String, limit: Int, limitMs: Int) throws -> [Float] {
        guard let base64 else {
            throw OpError(message: "missing '\(field)' field")
        }
        let samples = try PcmCodec.decode(base64)
        guard samples.count <= limit else {
            throw OpError(message: "audio is \(samples.count * 1000 / Self.sampleRate) ms; the limit is \(limitMs) ms")
        }
        return samples
    }

    /// A present reference must have exactly the mic sample count; an absent
    /// one becomes silence (noise suppression + dereverberation only).
    private func decodeReference(_ base64: String?, matching mic: [Float]) throws -> [Float] {
        guard let base64 else {
            return [Float](repeating: 0, count: mic.count)
        }
        let samples = try PcmCodec.decode(base64)
        guard samples.count == mic.count else {
            throw OpError(message: "mic (\(mic.count)) and reference (\(samples.count)) sample counts differ")
        }
        return samples
    }

    private func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
    }

    private func describe(_ error: Error) -> String {
        if let localized = error as? LocalizedError, let message = localized.errorDescription {
            return message
        }
        // String(describing:) uses the description of CustomStringConvertible
        // errors such as LocalVqeBundle.VerificationError.
        return String(describing: error)
    }
}
