#if os(macOS)
import AVFoundation
import Combine
import Foundation
import SpeechRuntimeCore

/// Where the dictation audio comes from.
enum AudioSource: String, CaseIterable, Identifiable {
    case microphone, microphoneAndSystem, system
    var id: String { rawValue }
    var usesMicrophone: Bool { self != .system }
    var usesSystem: Bool { self != .microphone }
}

/// A microphone client of the same authenticated streaming API used by `sr`.
@MainActor
final class LiveTranscriptionModel: ObservableObject {
    @Published private(set) var text = ""
    /// Whether the shared dictionary is applied to this session, and how many
    /// replacements it has made so far.
    @Published private(set) var dictionaryEnabled = false
    @Published private(set) var replacementCount = 0
    /// Applied at once, also in the middle of a session.
    @Published var audioSource: AudioSource { didSet { audioSourceChanged() } }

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
    private var capture: LiveAudioCapture?
    private var systemCapture: SystemAudioCapture?
    /// The last source whose inputs started; a failed switch returns to it.
    private var appliedSource: AudioSource?
    private var task: Task<Void, Never>?
    private var generation = 0
    private var awaitingPermission = false
    private var sourceSwitchError = false
    private var restoringAudioSource = false

    init() {
        audioSource = AudioSource(rawValue: UserDefaults.standard.string(forKey: "liveAudioSource") ?? "") ?? .microphone
    }

    func start(model: String, normalize: Bool) {
        guard !isStarting, !isRecording, !isStopping else { return }
        isStarting = true
        text = ""
        dictionaryEnabled = normalize
        replacementCount = 0
        errorMessage = nil
        sourceSwitchError = false
        warningMessage = nil
        generation += 1
        let currentGeneration = generation
        awaitingPermission = audioSource.usesMicrophone
        task = Task { [weak self] in
            guard let self else { return }
            var client: RuntimeClient?
            var streamID: String?
            do {
                // Microphone permission is asked only when the selected source uses it;
                // macOS asks for system audio permission when that capture starts.
                if audioSource.usesMicrophone {
                    guard await AVCaptureDevice.requestAccess(for: .audio) else {
                        throw LiveCaptureError.message(L("live.microphone.denied"))
                    }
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
                // One sink for the whole session: inputs attach to and detach from it
                // when the source changes, so the stream to the service is not interrupted.
                let capture = LiveAudioCapture(mode: audioSource)
                self.capture = capture
                try await self.startAudioSources(capture)
                try Task.checkCancellation()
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
                                let edits = response["edits"] as? [[String: Any]] ?? []
                                replacementCount += edits.filter { ($0["reason"] as? String) == "dictionary alias" }.count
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
            self.stopMicrophone()
            self.systemCapture?.stop()
            self.systemCapture = nil
            self.capture = nil
            self.appliedSource = nil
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
        stopMicrophone()
        systemCapture?.stop()
        systemCapture = nil
        capture?.finish()
    }

    /// Starts the inputs the selected source still lacks before stopping the
    /// others, so a failed switch never leaves the session without audio.
    private func startAudioSources(_ capture: LiveAudioCapture) async throws {
        if audioSource.usesMicrophone, engine == nil {
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw LiveCaptureError.message(L("live.microphone.missing"))
            }
            try capture.attachMicrophone(format: format)
            input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
                capture.append(buffer)
            }
            do { try engine.start() } catch { input.removeTap(onBus: 0); throw error }
            self.engine = engine
        }
        if audioSource.usesSystem, systemCapture == nil {
            let system = SystemAudioCapture(handler: { capture.appendSystem($0) }, failure: { capture.fail($0) })
            try await system.start()
            systemCapture = system
        }
        capture.setMode(audioSource)
        if !audioSource.usesMicrophone { stopMicrophone() }
        if !audioSource.usesSystem { systemCapture?.stop(); systemCapture = nil }
        appliedSource = audioSource
    }

    private func stopMicrophone() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }

    private func audioSourceChanged() {
        UserDefaults.standard.set(audioSource.rawValue, forKey: "liveAudioSource")
        guard !restoringAudioSource else { return }
        guard isRecording, let capture else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                if self.audioSource.usesMicrophone, self.engine == nil {
                    guard await AVCaptureDevice.requestAccess(for: .audio) else {
                        throw LiveCaptureError.message(L("live.microphone.denied"))
                    }
                }
                try await self.startAudioSources(capture)
                if self.sourceSwitchError {
                    self.errorMessage = nil
                    self.sourceSwitchError = false
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.errorMessage = error.localizedDescription
                self.sourceSwitchError = true
                // Keep transcribing from the inputs that already work.
                if let previous = self.appliedSource, previous != self.audioSource {
                    self.restoringAudioSource = true
                    self.audioSource = previous
                    self.restoringAudioSource = false
                }
            }
        }
    }
}

enum LiveCaptureError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(value) = self { return value }; return nil }
}

/// One sink for the ASR stream. The microphone arrives in its hardware format
/// and is converted here; system audio is already canonical. The mode decides
/// what is forwarded. The audio callback is serial. A bounded stream avoids
/// unlimited memory use if the daemon cannot keep up; overflow ends the session
/// rather than losing audio.
final class LiveAudioCapture: @unchecked Sendable {
    let samples: AsyncStream<[Float]>
    private let continuation: AsyncStream<[Float]>.Continuation
    private var normalizer: AudioNormalizer?
    private let lock = NSLock()
    private var storedFailure: Error?
    private var mode: AudioSource
    /// Canonical system samples waiting for the next microphone chunk.
    private var pendingSystem: [Float] = []
    var failure: Error? { lock.lock(); defer { lock.unlock() }; return storedFailure }

    init(mode: AudioSource) {
        self.mode = mode
        var saved: AsyncStream<[Float]>.Continuation!
        samples = AsyncStream(bufferingPolicy: .bufferingOldest(128)) { saved = $0 }
        continuation = saved
    }

    /// Creates the microphone converter once per session; the format must not change after.
    func attachMicrophone(format: AVAudioFormat) throws {
        lock.lock(); defer { lock.unlock() }
        if normalizer == nil { normalizer = try AudioNormalizer(inputFormat: format) }
    }

    func setMode(_ value: AudioSource) {
        lock.lock(); defer { lock.unlock() }
        mode = value
        pendingSystem.removeAll(keepingCapacity: true)
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard storedFailure == nil, let normalizer else { return }
        do {
            let microphone = try normalizer.append(buffer)
            switch mode {
            case .microphone: yield(microphone)
            case .microphoneAndSystem:
                // Microphone chunks set the pace; system audio is drained alongside them.
                // Halving keeps the sum in range when both sources are loud.
                let shared = min(microphone.count, pendingSystem.count)
                var mixed = microphone
                for index in 0..<shared { mixed[index] = (microphone[index] + pendingSystem[index]) / 2 }
                for index in shared..<microphone.count { mixed[index] = microphone[index] / 2 }
                pendingSystem.removeFirst(shared)
                yield(mixed)
            case .system: break
            }
        } catch { storedFailure = error; continuation.finish() }
    }

    func appendSystem(_ data: [Float]) {
        lock.lock(); defer { lock.unlock() }
        guard storedFailure == nil, !data.isEmpty else { return }
        switch mode {
        case .system: yield(data)
        case .microphoneAndSystem:
            pendingSystem.append(contentsOf: data)
            // The two sources run on different clocks; never lag behind by more than a second.
            let limit = Int(AudioNormalizer.outputSampleRate)
            if pendingSystem.count > limit { pendingSystem.removeFirst(pendingSystem.count - limit) }
        case .microphone: break
        }
    }

    func fail(_ error: Error) {
        lock.lock(); defer { lock.unlock() }
        guard storedFailure == nil else { return }
        storedFailure = error
        continuation.finish()
    }

    func finish() {
        lock.lock(); defer { lock.unlock() }
        do {
            if let tail = try normalizer?.finish(), !tail.isEmpty { yield(tail) }
        } catch { storedFailure = error }
        continuation.finish()
    }

    private func yield(_ data: [Float]) {
        guard !data.isEmpty else { return }
        if case .dropped = continuation.yield(data) {
            storedFailure = LiveCaptureError.message(L("live.audio.overflow"))
            continuation.finish()
        }
    }
}
#endif
