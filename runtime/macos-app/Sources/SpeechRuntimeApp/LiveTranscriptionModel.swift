#if os(macOS)
import AVFoundation
import Combine
import Foundation
import SpeechRuntimeCore

/// A microphone client of the same authenticated streaming API used by `sr`.
@MainActor
final class LiveTranscriptionModel: ObservableObject {
    @Published private(set) var text = ""

    /// Apply only if the selected source is still present after dictionary I/O.
    func applyCorrection(_ correction: LiveTranscriptCorrection) -> Bool {
        guard let corrected = correction.applying(to: text) else { return false }
        text = corrected
        return true
    }
    @Published private(set) var errorMessage: String?
    @Published private(set) var warningMessage: String?
    @Published private(set) var isRecording = false
    @Published private(set) var isStopping = false
    @Published private(set) var isStarting = false

    private var engine: AVAudioEngine?
    private var capture: MicrophoneCapture?
    private var task: Task<Void, Never>?
    private var generation = 0
    private var awaitingPermission = false

    func start(model: String, normalize: Bool) {
        guard !isStarting, !isRecording, !isStopping else { return }
        isStarting = true
        text = ""
        errorMessage = nil
        warningMessage = nil
        generation += 1
        let currentGeneration = generation
        awaitingPermission = true
        task = Task { [weak self] in
            guard let self else { return }
            var client: RuntimeClient?
            var streamID: String?
            do {
                guard await AVCaptureDevice.requestAccess(for: .audio) else {
                    throw LiveCaptureError.message("Microphone access denied. Allow access in System Settings.")
                }
                try Task.checkCancellation()
                self.awaitingPermission = false
                let opener = try RuntimeClient.local(requestTimeout: 120, resourceTimeout: 120)
                let api = try RuntimeClient.local(requestTimeout: 30, resourceTimeout: 45)
                client = api
                let opened = try await opener.openStream(model: model)
                guard let id = opened["stream"] as? String else {
                    throw LiveCaptureError.message("The service did not return a stream identifier.")
                }
                streamID = id
                try Task.checkCancellation()
                let engine = AVAudioEngine()
                let input = engine.inputNode
                let format = input.outputFormat(forBus: 0)
                guard format.sampleRate > 0, format.channelCount > 0 else {
                    throw LiveCaptureError.message("No microphone input is available.")
                }
                let capture = try MicrophoneCapture(format: format)
                self.engine = engine
                self.capture = capture
                input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
                    capture.append(buffer)
                }
                try engine.start()
                self.isStarting = false
                self.isRecording = true
                var cursor = 0
                @MainActor func drain(_ wait: Double) async throws -> Bool {
                    let response = try await api.events(stream: id, since: cursor, wait: wait)
                    cursor = response["next"] as? Int ?? cursor
                    for event in response["events"] as? [[String: Any]] ?? [] {
                        let data = event["data"] as? [String: Any] ?? [:]
                        if event["event"] as? String == "error" {
                            throw LiveCaptureError.message(data["message"] as? String ?? "Transcription failed.")
                        }
                        guard event["event"] as? String == "final",
                              let raw = data["text"] as? String, !raw.isEmpty else { continue }
                        var result = raw
                        if normalize {
                            do {
                                let response = try await api.normalizeText(raw)
                                if let warnings = response["warnings"] as? [String], !warnings.isEmpty {
                                    self.warningMessage = warnings.joined(separator: "\n")
                                }
                                guard response["raw_text"] as? String == raw,
                                      let normalized = response["text"] as? String else {
                                    throw LiveCaptureError.message("Dictionary normalization returned an invalid response.")
                                }
                                result = normalized
                            } catch {
                                if !self.text.isEmpty { self.text += " " }
                                self.text += raw
                                throw error
                            }
                        }
                        if !self.text.isEmpty { self.text += " " }
                        self.text += result
                    }
                    return response["ended"] as? Bool == true
                }
                for await samples in capture.samples {
                    try Task.checkCancellation()
                    if !samples.isEmpty { _ = try await api.streamAudio(stream: id, pcm: samples) }
                    _ = try await drain(0)
                }
                if let failure = capture.failure { throw failure }
                _ = try await api.endStream(id)
                let deadline = Date().addingTimeInterval(120)
                var ended = false
                while !ended && Date() < deadline { ended = try await drain(0.2) }
                guard ended else { throw LiveCaptureError.message("Timed out waiting for the final transcript.") }
            } catch is CancellationError {
                // Starting was cancelled by the user.
            } catch {
                if !Task.isCancelled && self.generation == currentGeneration {
                    self.errorMessage = error.localizedDescription
                }
            }
            guard self.generation == currentGeneration else { return }
            self.engine?.inputNode.removeTap(onBus: 0)
            self.engine?.stop()
            self.engine = nil
            self.capture = nil
            if let client, let streamID { _ = try? await client.cancelStream(streamID) }
            self.isStarting = false
            self.awaitingPermission = false
            self.isRecording = false
            self.isStopping = false
            self.task = nil
        }
    }

    func stop() {
        if isStarting {
            task?.cancel()
            if awaitingPermission {
                generation += 1
                awaitingPermission = false
                isStarting = false
                task = nil
            } else {
                isStarting = false
                isStopping = true
            }
            return
        }
        guard isRecording, !isStopping else { return }
        isStopping = true
        isRecording = false
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        capture?.finish()
    }
}

private enum LiveCaptureError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(value) = self { return value }; return nil }
}

/// The audio callback is serial. A bounded stream avoids unlimited memory use if
/// the daemon cannot keep up; overflow ends the session rather than losing audio.
private final class MicrophoneCapture: @unchecked Sendable {
    let samples: AsyncStream<[Float]>
    private let continuation: AsyncStream<[Float]>.Continuation
    private let normalizer: AudioNormalizer
    private let lock = NSLock()
    private var storedFailure: Error?
    var failure: Error? { lock.lock(); defer { lock.unlock() }; return storedFailure }

    init(format: AVAudioFormat) throws {
        normalizer = try AudioNormalizer(inputFormat: format)
        var saved: AsyncStream<[Float]>.Continuation!
        samples = AsyncStream(bufferingPolicy: .bufferingOldest(128)) { saved = $0 }
        continuation = saved
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard storedFailure == nil else { return }
        do {
            let data = try normalizer.append(buffer)
            if case .dropped = continuation.yield(data) {
                storedFailure = LiveCaptureError.message("Transcription could not keep up with the microphone.")
                continuation.finish()
            }
        } catch { storedFailure = error; continuation.finish() }
    }

    func finish() {
        lock.lock(); defer { lock.unlock() }
        do {
            let tail = try normalizer.finish()
            if !tail.isEmpty, case .dropped = continuation.yield(tail) {
                storedFailure = LiveCaptureError.message("Transcription could not keep up with the microphone.")
            }
        } catch { storedFailure = error }
        continuation.finish()
    }
}
#endif
