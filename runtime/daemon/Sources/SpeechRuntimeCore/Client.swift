import Foundation
import Darwin

/// Thin client used by `sr` and by tests. It only speaks the loopback HTTP API, exactly like any
/// third-party app would, so a passing CLI run is evidence about the API and not about internals.
public struct RuntimeClient: Sendable {
    public var baseURL: URL
    public var token: String
    private let session: URLSession

    public init(baseURL: URL, token: String, requestTimeout: TimeInterval = 600, resourceTimeout: TimeInterval = 900) {
        self.baseURL = baseURL
        self.token = token
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        self.session = URLSession(configuration: config)
    }

    public static func local(requestTimeout: TimeInterval = 600, resourceTimeout: TimeInterval = 900) throws -> RuntimeClient {
        let token = try String(contentsOf: Paths.token, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw Failure.transport("Runtime authentication token is empty") }
        let endpoint = localEndpoint()
        return RuntimeClient(baseURL: endpoint, token: token, requestTimeout: requestTimeout, resourceTimeout: resourceTimeout)
    }

    private static func localEndpoint() -> URL {
        if let data = try? Data(contentsOf: Paths.activeServer),
           let active = try? JSONDecoder().decode(ActiveServerEndpoint.self, from: data),
           kill(active.processID, 0) == 0, let url = active.url {
            return url
        }
        if let config = try? RuntimeConfig.load(at: Paths.config),
           let url = ActiveServerEndpoint(bindAddress: config.bindAddress, port: config.port,
                                          basePath: config.basePath, processID: -1).url {
            return url
        }
        return URL(string: "http://127.0.0.1:8477")!
    }

    public enum Failure: LocalizedError, CustomStringConvertible {
        case http(Int, String)
        case transport(String)

        public var errorDescription: String? { description }
        public var description: String {
            switch self {
            case .http(let status, let message): return "HTTP \(status): \(message)"
            case .transport(let message): return message
            }
        }
    }

    private func send(
        _ method: String,
        _ path: String,
        query: [String: String] = [:],
        body: Data? = nil,
        contentType: String = "application/json",
        headers: [String: String] = [:]
    ) async throws -> [String: Any] {
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = body
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        do {
            let (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else {
                throw Failure.transport("Runtime returned a non-HTTP response")
            }
            let status = http.statusCode
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            guard status / 100 == 2 else {
                throw Failure.http(status, object?["error"] as? String ?? String(data: data, encoding: .utf8) ?? "")
            }
            guard let object else {
                throw Failure.transport("Invalid JSON object from \(method) \(path)")
            }
            return object
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as Failure {
            throw error
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw Failure.transport("cannot reach \(baseURL.absoluteString): \(error.localizedDescription)")
        }
    }

    public func health() async throws -> [String: Any] {
        try await send("GET", "/health")
    }

    public func models() async throws -> [String: Any] {
        try await send("GET", "/v1/models")
    }

    /// Explicit shared-dictionary processing. ASR and the legacy stateless postprocessor
    /// keep their existing contracts; the caller owns whether to display/apply proposals.
    public func normalizeText(
        _ text: String,
        cleanup: Bool = true,
        suggestSimilar: Bool = false,
        suggestRepairs: Bool = false
    ) async throws -> [String: Any] {
        let body: [String: Any] = [
            "text": text, "cleanup": cleanup,
            "suggest_similar": suggestSimilar, "suggest_repairs": suggestRepairs,
        ]
        return try await send("POST", "/v1/text/normalize",
                              body: JSONSerialization.data(withJSONObject: body))
    }

    /// Availability of the optional audio features, from `GET /v1/audio/features`.
    public func features() async throws -> [String: Any] {
        try await send("GET", "/v1/audio/features")
    }

    public func load(model: String, backend: String? = nil) async throws -> [String: Any] {
        var body: [String: Any] = ["model": model]
        if let backend { body["backend"] = backend }
        return try await send("POST", "/v1/models/load", body: try JSONSerialization.data(withJSONObject: body))
    }

    public func unload(model: String) async throws -> [String: Any] {
        try await send("POST", "/v1/models/unload", body: try JSONSerialization.data(withJSONObject: ["model": model]))
    }

    public func transcribe(
        wav: Data,
        model: String,
        language: String? = nil,
        windowMs: Int? = nil,
        priority: String = "batch"
    ) async throws -> [String: Any] {
        var query = ["model": model, "priority": priority]
        if let language { query["language"] = language }
        if let windowMs { query["window_ms"] = String(windowMs) }
        return try await send("POST", "/v1/audio/transcriptions", query: query, body: wav, contentType: "audio/wav")
    }

    /// Optional Smart Turn prediction over canonical 16 kHz mono samples.
    public func turn(pcm: [Float]) async throws -> [String: Any] {
        try await send("POST", "/v1/audio/turn", body: LocalPCM.encode(pcm),
                       contentType: "application/octet-stream",
                       headers: ["X-Sample-Format": "f32le", "X-Sample-Rate": "16000", "X-Channel-Count": "1"])
    }

    /// Optional post-transcription annotation; never changes ASR or streaming.
    /// Long explicit calls (managed model invocation) can legitimately take minutes, so this
    /// helper reuses the same session that already allows 600 s per request / 900 s overall.
    public func diarizationStatus() async throws -> [String: Any] {
        try await send("GET", "/v1/diarization")
    }

    /// Optional one-shot speech enhancement (JSON form with base64 audio).
    /// `mic`/`reference` are WAV files or raw PCM; raw defaults to 16 kHz mono.
    public func enhance(
        mic: Data,
        reference: Data? = nil,
        sampleFormat: String? = nil,
        model: String? = nil,
        sampleRate: Double? = nil,
        channelCount: Int? = nil
    ) async throws -> [String: Any] {
        var body: [String: Any] = ["mic_base64": mic.base64EncodedString()]
        if let reference { body["reference_base64"] = reference.base64EncodedString() }
        if let sampleFormat { body["sample_format"] = sampleFormat }
        if let model { body["model"] = model }
        if let sampleRate { body["sample_rate"] = sampleRate }
        if let channelCount { body["channel_count"] = channelCount }
        return try await send("POST", "/v1/audio/enhance", body: try JSONSerialization.data(withJSONObject: body))
    }

    public func diarize(
        segments: [[String: Any]],
        mode: String = "source",
        systemWAV: Data? = nil,
        systemAudioOffsetMs: Int = 0
    ) async throws -> [String: Any] {
        var body: [String: Any] = [
            "mode": mode,
            "segments": segments,
            "system_audio_offset_ms": systemAudioOffsetMs,
        ]
        if let systemWAV { body["system_audio_base64"] = systemWAV.base64EncodedString() }
        return try await send("POST", "/v1/audio/diarization",
                              body: try JSONSerialization.data(withJSONObject: body))
    }

    public func openStream(model: String, config: [String: Any] = [:]) async throws -> [String: Any] {
        var body: [String: Any] = ["model": model, "config": config]
        if let language = config["language"] { body["language"] = language }
        return try await send("POST", "/v1/streams", body: try JSONSerialization.data(withJSONObject: body))
    }

    public func streamAudio(stream: String, pcm: [Float], sequence: Int? = nil) async throws -> [String: Any] {
        let body = LocalPCM.encode(pcm)
        var headers = ["X-Sample-Format": "f32le", "X-Sample-Rate": "16000"]
        if let sequence { headers["X-Stream-Sequence"] = String(sequence) }
        return try await send(
            "POST", "/v1/streams/audio", query: ["stream": stream],
            body: body, contentType: "application/octet-stream",
            headers: headers
        )
    }

    public func endStream(_ id: String) async throws -> [String: Any] {
        try await send("POST", "/v1/streams/end", query: ["stream": id])
    }

    public func events(stream: String, since: Int, wait: Double) async throws -> [String: Any] {
        try await send("GET", "/v1/streams/events", query: [
            "stream": stream, "since": String(since), "wait": String(format: "%.2f", wait),
        ])
    }

    public func cancelStream(_ id: String) async throws -> [String: Any] {
        try await send("DELETE", "/v1/streams", query: ["stream": id])
    }

    /// Optional streaming speech enhancement: pushes canonical 16 kHz mono samples.
    public func enhanceStreamOpen(model: String? = nil) async throws -> [String: Any] {
        var body: [String: Any] = [:]
        if let model { body["model"] = model }
        return try await send("POST", "/v1/enhance/streams", body: try JSONSerialization.data(withJSONObject: body))
    }

    public func enhanceStreamAudio(
        stream: String,
        mic: Data,
        reference: Data? = nil,
        sampleFormat: String = "f32le"
    ) async throws -> [String: Any] {
        if let reference {
            let body: [String: Any] = [
                "mic_base64": mic.base64EncodedString(),
                "reference_base64": reference.base64EncodedString(),
                "sample_format": sampleFormat,
                "sample_rate": 16_000,
                "channels": 1,
            ]
            return try await send(
                "POST", "/v1/enhance/streams/audio", query: ["stream": stream],
                body: try JSONSerialization.data(withJSONObject: body)
            )
        }
        return try await send(
            "POST", "/v1/enhance/streams/audio", query: ["stream": stream],
            body: mic, contentType: "application/octet-stream",
            headers: ["X-Sample-Format": sampleFormat]
        )
    }

    public func enhanceStreamEnd(_ id: String) async throws -> [String: Any] {
        try await send("POST", "/v1/enhance/streams/end", query: ["stream": id])
    }

    public func enhanceStreamCancel(_ id: String) async throws -> [String: Any] {
        try await send("DELETE", "/v1/enhance/streams", query: ["stream": id])
    }
}

public enum LocalPCM {
    public static func encode(_ samples: [Float]) -> Data {
        var data = Data(capacity: samples.count * 4)
        for sample in samples {
            var bits = sample.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }
        return data
    }

    /// Decodes 16-bit PCM WAV into 16 kHz mono floats if the file is already 16 kHz.
    public static func decodeWAV(_ data: Data) throws -> (samples: [Float], rate: Double) {
        let decoded = try Audio.decodeWAV(data)
        return (decoded.samples, decoded.sampleRate)
    }
}

/// Stage-separated latency for one streaming final. Pure arithmetic, unit-tested directly:
/// `e2e` is wall time from feeding the audio position `last_voice_ms` to receipt of the final;
/// `silence` is the endpointer's silence window scaled by the feed speed; `delivery` is the
/// remainder after subtracting queue and ASR, clamped at zero (raw kept alongside).
public struct StreamLatency: Sendable, Equatable {
    public var e2eMs: Int
    public var silenceMs: Int
    public var queueMs: Int
    public var asrMs: Int
    /// `e2e - silence - queue - asr`, clamped to >= 0.
    public var deliveryMs: Int
    /// Same as `deliveryMs` without clamping; negative values mean the stages over-explain e2e.
    public var rawDeliveryMs: Int

    public static func stages(
        fed: Date,
        receipt: Date,
        silenceAudioMs: Double,
        queueMs: Int,
        asrMs: Int,
        speed: Double
    ) -> StreamLatency {
        let effectiveSpeed = speed > 0 ? speed : 1
        let e2e = max(receipt.timeIntervalSince(fed) * 1000, 0)
        let silence = silenceAudioMs / effectiveSpeed
        let rawDelivery = e2e - silence - Double(queueMs) - Double(asrMs)
        return StreamLatency(
            e2eMs: Int(e2e.rounded()),
            silenceMs: Int(silence.rounded()),
            queueMs: queueMs,
            asrMs: asrMs,
            deliveryMs: Int(max(rawDelivery, 0).rounded()),
            rawDeliveryMs: Int(rawDelivery.rounded())
        )
    }
}
