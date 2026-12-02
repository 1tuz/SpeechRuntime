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
    /// Finals in spoken order; `text` is their rendered join. Late ASR answers
    /// slot in by capture time instead of the order responses arrived.
    @Published private(set) var segments: [TranscriptSegment] = []
    /// Whether the shared dictionary is applied to this session, and how many
    /// replacements it has made so far.
    @Published private(set) var dictionaryEnabled = false
    @Published private(set) var replacementCount = 0
    /// Applied at once, also in the middle of a session.
    @Published var audioSource: AudioSource { didSet { audioSourceChanged() } }

    /// Applies the reviewed correction to the owning segment. The stored range is
    /// UTF-16 against the rendered transcript; a selection spanning segments is
    /// refused because it would mix two ASR answers. The segment text is
    /// re-checked because a late final may have been inserted meanwhile.
    func applyCorrection(_ correction: LiveTranscriptCorrection) -> Bool {
        var pieces: [String] = []
        var offsets: [Int] = []
        var offset = 0
        for index in segments.indices {
            pieces.append(renderedSegment(at: index))
            offsets.append(offset)
            offset += (pieces[index] as NSString).length
            if index < segments.count - 1 {
                offset += (separatorBetween(index, index + 1) as NSString).length
            }
        }
        for index in segments.indices {
            let pieceLength = (pieces[index] as NSString).length
            guard correction.range.location >= offsets[index],
                  correction.range.location + correction.range.length <= offsets[index] + pieceLength else { continue }
            // Map the range into the segment's own text, past the optional label.
            let labelLength = pieceLength - (segments[index].text as NSString).length
            var local = correction.range
            local.location = correction.range.location - offsets[index] - labelLength
            guard local.location >= 0 else { return false }
            let segmentText = segments[index].text
            let nsSegment = segmentText as NSString
            guard Range(local, in: segmentText) != nil,
                  local.location + local.length <= nsSegment.length,
                  nsSegment.substring(with: local) == correction.original else { return false }
            segments[index].text = nsSegment.replacingCharacters(in: local, with: correction.replacement)
            rebuildText()
            return true
        }
        return false
    }
    @Published private(set) var errorMessage: String?
    @Published private(set) var warningMessage: String?
    /// One exclusive microphone input mode: raw signal, macOS Voice Processing,
    /// or the optional LocalVQE sidecar. Apple Voice Processing and LocalVQE
    /// must never run together; "none" stays the safe default until the Apple
    /// path is validated on real call audio.
    @Published var micProcessing: MicrophoneProcessingMode {
        didSet { UserDefaults.standard.set(micProcessing.rawValue, forKey: "liveMicProcessing") }
    }
    /// Ask Smart Turn after an energy-detected microphone pause. Disabled by default.
    @Published var smartTurnEnabled: Bool {
        didSet {
            UserDefaults.standard.set(smartTurnEnabled, forKey: "liveSmartTurnEnabled")
            if oldValue != smartTurnEnabled { smartTurnAudioGeneration += 1 }
        }
    }
    @Published private(set) var isRecording = false
    @Published private(set) var isStopping = false
    @Published private(set) var isStarting = false

    private var engine: AVAudioEngine?
    private var capture: LiveAudioCapture?
    private var systemCapture: SystemAudioCapture?
    private let audioReference = LiveAudioReference()
    private var streamAPI: RuntimeClient?
    private var streamModel: String?
    private var streamIDs: [AudioTrack: String] = [:]
    private var streamCursors: [AudioTrack: Int] = [:]
    private var enhancementStreamID: String?
    private var enhancementInputSamples = 0
    private var enhancementOutputSamples = 0
    private var transcriptSources: Set<AudioTrack> = []
    /// Per-track ends of the last inserted final and of the most recently pushed
    /// audio, on the shared capture timeline. A broken converter timeline
    /// (discontinuity, missing timestamps) marks the track so its finals fall
    /// back to arrival order instead of inventing positions.
    private var trackFinalEnd: [AudioTrack: TimeInterval] = [:]
    private var trackHead: [AudioTrack: TimeInterval] = [:]
    private var trackTimelineBroken: Set<AudioTrack> = []
    private var segmentCounter = 0
    /// The last source whose inputs started; a failed switch returns to it.
    private var appliedSource: AudioSource?
    private var task: Task<Void, Never>?
    private var generation = 0
    private var awaitingPermission = false
    private var sourceSwitchError = false
    private var restoringAudioSource = false
    private var smartTurnFailed = false
    private var smartTurnAudioGeneration = 0
    private var smartTurnRequestInFlight = false

    init() {
        audioSource = AudioSource(rawValue: UserDefaults.standard.string(forKey: "liveAudioSource") ?? "") ?? .microphone
        // One-time migration: the old LocalVQE toggle maps onto the exclusive mode.
        if let raw = UserDefaults.standard.string(forKey: "liveMicProcessing"),
           let mode = MicrophoneProcessingMode(rawValue: raw) {
            micProcessing = mode
        } else if UserDefaults.standard.bool(forKey: "liveLocalVQEEnabled") {
            micProcessing = .localVQE
        } else {
            micProcessing = .none
        }
        smartTurnEnabled = UserDefaults.standard.bool(forKey: "liveSmartTurnEnabled")
    }

    func start(model: String, normalize: Bool) {
        guard !isStarting, !isRecording, !isStopping else { return }
        isStarting = true
        text = ""
        segments = []
        segmentCounter = 0
        trackFinalEnd = [:]
        trackHead = [:]
        trackTimelineBroken = []
        dictionaryEnabled = normalize
        replacementCount = 0
        errorMessage = nil
        sourceSwitchError = false
        warningMessage = nil
        smartTurnFailed = false
        smartTurnAudioGeneration = 0
        smartTurnRequestInFlight = false
        transcriptSources = []
        streamIDs = [:]
        streamCursors = [:]
        enhancementStreamID = nil
        enhancementInputSamples = 0
        enhancementOutputSamples = 0
        audioReference.reset()
        streamModel = model
        generation += 1
        let currentGeneration = generation
        awaitingPermission = audioSource.usesMicrophone
        task = Task { [weak self] in
            guard let self else { return }
            var client: RuntimeClient?
            var streamsEnded = false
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
                self.streamAPI = opener
                try await self.ensureStreams(for: self.audioSource)
                try await self.ensureEnhancementStream(for: self.audioSource)
                try Task.checkCancellation()
                let capture = LiveAudioCapture(
                    mode: audioSource,
                    delayMicrophoneForReference: micProcessing == .localVQE && audioSource == .microphoneAndSystem)
                self.capture = capture
                try await self.startAudioSources(capture)
                try Task.checkCancellation()
                self.isStarting = false
                self.isRecording = true
                @MainActor func drain(_ track: AudioTrack, _ wait: Double, end: TimeInterval?) async throws -> Bool {
                    guard let id = self.streamIDs[track] else { return true }
                    let cursor = self.streamCursors[track, default: 0]
                    let response = try await api.events(stream: id, since: cursor, wait: wait)
                    self.streamCursors[track] = response["next"] as? Int ?? cursor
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
                                try Task.checkCancellation()
                                self.warningMessage = error.localizedDescription
                            }
                        }
                        self.append(result, from: track, end: end)
                    }
                    return response["ended"] as? Bool == true
                }
                var pauseDetector = SmartTurnPauseDetector()
                for await packet in capture.samples {
                    try Task.checkCancellation()
                    guard let id = self.streamIDs[packet.track] else { continue }
                    var samplesForTurn = packet.samples
                    if !packet.samples.isEmpty {
                        if packet.track == .microphone, let enhancementID = self.enhancementStreamID {
                            // A failed push may have advanced the stateful enhancement stream.
                            // Retrying raw audio could duplicate or omit samples, so fail the
                            // session instead of silently switching a partially enhanced track.
                            let reference = self.audioSource == .microphoneAndSystem
                                ? self.audioReference.samples(start: packet.captureTime, count: packet.samples.count)
                                : nil
                            let response = try await api.enhanceStreamAudio(
                                stream: enhancementID, mic: LocalPCM.encode(packet.samples),
                                reference: reference.map(LocalPCM.encode))
                            let enhanced = try Self.enhancedSamples(response)
                            samplesForTurn = enhanced
                            self.enhancementInputSamples += packet.samples.count
                            self.enhancementOutputSamples += enhanced.count
                            if !enhanced.isEmpty { _ = try await api.streamAudio(stream: id, pcm: enhanced) }
                        } else {
                            _ = try await api.streamAudio(stream: id, pcm: packet.samples)
                        }
                    }
                    // Advance the track's head on the shared capture timeline so a
                    // final drained right after this push is placed where it was
                    // spoken, not when the HTTP answer arrived.
                    if let time = packet.captureTime {
                        self.trackHead[packet.track] = time + Double(packet.samples.count) / 16_000
                    } else {
                        // No timestamp means the converter timeline broke; the
                        // track's finals fall back to arrival order.
                        self.trackTimelineBroken.insert(packet.track)
                    }
                    // Auto-completion is limited to microphone-only dictation. A pause
                    // in a meeting or system-audio track must not stop the whole session.
                    if self.smartTurnEnabled, self.audioSource == .microphone,
                       packet.track == .microphone, !self.smartTurnFailed {
                        switch pauseDetector.append(samplesForTurn) {
                        case .some(.speech):
                            self.smartTurnAudioGeneration += 1
                        case .some(.pause(let candidate)):
                            guard !self.smartTurnRequestInFlight else { break }
                            self.smartTurnRequestInFlight = true
                            let audioGeneration = self.smartTurnAudioGeneration
                            let voiceSequence = packet.voiceSequence
                            Task { [weak self] in
                                guard let self else { return }
                                do {
                                    let result = try await api.turn(pcm: candidate)
                                    if self.generation == currentGeneration {
                                        self.smartTurnRequestInFlight = false
                                    }
                                    // Ignore a stale positive decision if speech resumed
                                    // while the optional model was evaluating the pause.
                                    guard self.generation == currentGeneration,
                                          self.isRecording, self.smartTurnEnabled,
                                          self.audioSource == .microphone,
                                          self.smartTurnAudioGeneration == audioGeneration,
                                          capture.latestVoicePacketSequence == voiceSequence else { return }
                                    if result["is_turn_complete"] as? Bool == true { self.stop() }
                                } catch {
                                    if self.generation == currentGeneration {
                                        self.smartTurnRequestInFlight = false
                                    }
                                    guard self.generation == currentGeneration,
                                          self.smartTurnAudioGeneration == audioGeneration else { return }
                                    // Smart Turn is optional. Keep the ASR stream and captured
                                    // audio alive when its model or endpoint is unavailable.
                                    self.smartTurnFailed = true
                                    self.warningMessage = L("live.smart-turn.unavailable") + " " + error.localizedDescription
                                }
                            }
                        case nil:
                            break
                        }
                    } else if self.audioSource != .microphone || !self.smartTurnEnabled {
                        pauseDetector.reset()
                    }
                    for track in AudioTrack.allCases where self.streamIDs[track] != nil {
                        _ = try await drain(track, 0, end: self.currentTimelineEnd(for: track))
                    }
                }
                if let failure = capture.failure { throw failure }
                if let enhancementID = self.enhancementStreamID {
                    let response = try await api.enhanceStreamEnd(enhancementID)
                    let tail = try Self.enhancedSamples(response)
                    self.enhancementOutputSamples += tail.count
                    if !tail.isEmpty, let micStream = self.streamIDs[.microphone] {
                        _ = try await api.streamAudio(stream: micStream, pcm: tail)
                    }
                    guard self.enhancementOutputSamples == self.enhancementInputSamples else {
                        throw LiveCaptureError.message(L("live.local-vqe.lengthMismatch"))
                    }
                    self.enhancementStreamID = nil
                }
                for id in self.streamIDs.values { _ = try await api.endStream(id) }
                let deadline = Date().addingTimeInterval(120)
                var ended = Set<AudioTrack>()
                while ended.count < self.streamIDs.count && Date() < deadline {
                    for track in AudioTrack.allCases where self.streamIDs[track] != nil && !ended.contains(track) {
                        if try await drain(track, 0.2, end: self.currentTimelineEnd(for: track)) { ended.insert(track) }
                    }
                }
                guard ended.count == self.streamIDs.count else {
                    throw LiveCaptureError.message("Timed out waiting for the final transcript.")
                }
                streamsEnded = true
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
            if !streamsEnded, let client {
                if let enhancementID = self.enhancementStreamID {
                    _ = try? await client.enhanceStreamCancel(enhancementID)
                }
                for id in self.streamIDs.values { _ = try? await client.cancelStream(id) }
            }
            self.enhancementStreamID = nil
            self.streamIDs = [:]
            self.streamCursors = [:]
            self.streamAPI = nil
            self.streamModel = nil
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
            if micProcessing == .appleVoice {
                do {
                    // Voice processing must be enabled before the tap and before
                    // the working format is read: enabling it switches the input
                    // node to the voice-processing format.
                    try input.setVoiceProcessingEnabled(true)
                } catch {
                    // Explicit notice; capture continues with the raw signal.
                    warningMessage = L("live.mic-processing.apple-unavailable")
                }
            }
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw LiveCaptureError.message(L("live.microphone.missing"))
            }
            try capture.attachMicrophone(format: format)
            input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, when in
                let captureTime = when.isHostTimeValid
                    ? AVAudioTime.seconds(forHostTime: when.hostTime)
                    : nil
                capture.append(buffer, captureTime: captureTime)
            }
            do { try engine.start() } catch { input.removeTap(onBus: 0); throw error }
            self.engine = engine
        }
        if audioSource.usesSystem, systemCapture == nil {
            let reference = audioReference
            let system = SystemAudioCapture(handler: { samples, captureTime in
                reference.append(samples, at: captureTime)
                capture.appendSystem(samples, captureTime: captureTime)
            }, failure: { capture.fail($0) })
            try await system.start()
            systemCapture = system
        }
        capture.setMode(
            audioSource,
            delayMicrophoneForReference: micProcessing == .localVQE && audioSource == .microphoneAndSystem)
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
        smartTurnAudioGeneration += 1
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
                try await self.ensureStreams(for: self.audioSource)
                try await self.ensureEnhancementStream(for: self.audioSource)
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

    /// Inserts a final in spoken order. Bounds come from the same track: the
    /// start is where the previous final ended, the end is the head of pushed
    /// audio when the answer was drained. Segments without a timeline keep
    /// arrival order at the end; accepted corrections live inside their own
    /// segment, so a late insertion never overwrites them.
    private func append(_ value: String, from track: AudioTrack, end: TimeInterval?) {
        guard !value.isEmpty else { return }
        transcriptSources.insert(track)
        // A track's first timed final anchors at its end: the start on this track
        // is unknown, but the end still orders it against other tracks.
        let start = end == nil ? nil : (trackFinalEnd[track] ?? end)
        let segment = TranscriptSegment(id: segmentCounter, track: track, start: start, end: end, text: value)
        segmentCounter += 1
        segments.append(segment)
        segments.sort {
            let lhs = $0.start ?? .infinity, rhs = $1.start ?? .infinity
            return lhs == rhs ? $0.id < $1.id : lhs < rhs
        }
        trackFinalEnd[track] = end
        rebuildText()
    }

    /// Pause that starts a new paragraph; a threshold not yet tuned on real
    /// recordings. Source changes and multi-source sessions always break.
    private static let paragraphGap: TimeInterval = 2.0

    private func label(for track: AudioTrack) -> String {
        track == .microphone ? L("live.track.microphone") : L("live.track.system")
    }

    private func renderedSegment(at index: Int) -> String {
        guard transcriptSources.count > 1 else { return segments[index].text }
        return "\(label(for: segments[index].track)): \(segments[index].text)"
    }

    private func separatorBetween(_ first: Int, _ second: Int) -> String {
        let a = segments[first], b = segments[second]
        if transcriptSources.count > 1 || a.track != b.track { return "\n\n" }
        // Same track: a measured pause becomes a paragraph break. Without a
        // timeline the finals stay joined like consecutive dictation.
        guard let end = a.end, let start = b.start, start - end >= Self.paragraphGap else { return " " }
        return "\n\n"
    }

    private func rebuildText() {
        var joined = ""
        for index in segments.indices {
            if index > 0 { joined += separatorBetween(index - 1, index) }
            joined += renderedSegment(at: index)
        }
        text = joined
    }

    /// End of the most recently pushed audio for the track, or nil when its
    /// timeline is broken — finals then keep arrival order.
    private func currentTimelineEnd(for track: AudioTrack) -> TimeInterval? {
        trackTimelineBroken.contains(track) ? nil : trackHead[track]
    }

    private func ensureStreams(for source: AudioSource) async throws {
        guard let api = streamAPI, let model = streamModel else { return }
        for track in Self.tracks(for: source) where streamIDs[track] == nil {
            let opened = try await api.openStream(model: model, config: ["source": track.sourceTag])
            guard let id = opened["stream"] as? String else {
                throw LiveCaptureError.message("The service did not return a stream identifier.")
            }
            streamIDs[track] = id
            streamCursors[track] = 0
        }
    }

    private func ensureEnhancementStream(for source: AudioSource) async throws {
        guard micProcessing == .localVQE, source.usesMicrophone, enhancementStreamID == nil,
              let api = streamAPI else { return }
        do {
            let response = try await api.enhanceStreamOpen(model: "local-vqe")
            guard let id = response["stream"] as? String, !id.isEmpty else {
                throw LiveCaptureError.message(L("error.response"))
            }
            enhancementStreamID = id
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // No microphone samples have been sent to LocalVQE yet, so raw ASR is
            // a complete and safe fallback when the optional component is absent.
            warningMessage = L("live.local-vqe.unavailable")
            enhancementStreamID = nil
        }
    }

    private static func enhancedSamples(_ response: [String: Any]) throws -> [Float] {
        guard response["sample_format"] as? String == "f32le",
              let encoded = response["samples_base64"] as? String,
              let data = Data(base64Encoded: encoded), data.count.isMultiple(of: 4),
              let expectedCount = response["samples"] as? Int,
              expectedCount == data.count / 4 else {
            throw LiveCaptureError.message(L("error.response"))
        }
        var samples: [Float] = []
        samples.reserveCapacity(expectedCount)
        for offset in stride(from: 0, to: data.count, by: 4) {
            let bits = UInt32(data[offset])
                | (UInt32(data[offset + 1]) << 8)
                | (UInt32(data[offset + 2]) << 16)
                | (UInt32(data[offset + 3]) << 24)
            let sample = Float(bitPattern: bits)
            guard sample.isFinite else { throw LiveCaptureError.message(L("error.response")) }
            samples.append(sample)
        }
        return samples
    }

    private static func tracks(for source: AudioSource) -> [AudioTrack] {
        switch source {
        case .microphone: [.microphone]
        case .system: [.system]
        case .microphoneAndSystem: [.microphone, .system]
        }
    }
}

enum LiveCaptureError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(value) = self { return value }; return nil }
}

/// Exclusive microphone input processing for live capture.
enum MicrophoneProcessingMode: String, CaseIterable {
    case none
    case appleVoice
    case localVQE
}

/// One final utterance with its approximate place on the shared capture
/// timeline (seconds since the track's first timestamped buffer). Bounds are
/// the previous and current final edges of the same track; both are nil when
/// the timeline is unavailable.
struct TranscriptSegment: Identifiable, Equatable {
    let id: Int
    let track: AudioTrack
    let start: TimeInterval?
    let end: TimeInterval?
    var text: String
}

enum AudioTrack: String, CaseIterable, Hashable, Sendable {
    case microphone, system
    var sourceTag: String { self == .microphone ? "mic" : "system" }
}

struct LiveAudioPacket: Sendable {
    let track: AudioTrack
    let samples: [Float]
    let captureTime: TimeInterval?
    let voiceSequence: Int
}

/// Keeps the microphone and system audio in separate canonical sample streams.
/// The audio callbacks are serial per source. A bounded stream avoids
/// unlimited memory use if the daemon cannot keep up; overflow ends the session
/// rather than losing audio.
final class LiveAudioCapture: @unchecked Sendable {
    let samples: AsyncStream<LiveAudioPacket>
    private let continuation: AsyncStream<LiveAudioPacket>.Continuation
    private var normalizer: AudioNormalizer?
    private let lock = NSLock()
    private var storedFailure: Error?
    private var mode: AudioSource
    private var voicePacketSequence = 0
    private var delayMicrophoneForReference: Bool
    private var pendingMicrophone: (samples: [Float], captureTime: TimeInterval?, voiceSequence: Int)?
    private var microphoneTimelineStart: TimeInterval?
    private var microphoneOutputSampleCount = 0
    private var microphoneInputEndTime: TimeInterval?
    private var microphoneHasSeenInput = false
    private var microphoneTimelineValid = true
    var failure: Error? { lock.lock(); defer { lock.unlock() }; return storedFailure }
    var latestVoicePacketSequence: Int { lock.lock(); defer { lock.unlock() }; return voicePacketSequence }

    init(mode: AudioSource, delayMicrophoneForReference: Bool = false) {
        self.mode = mode
        self.delayMicrophoneForReference = delayMicrophoneForReference
        var saved: AsyncStream<LiveAudioPacket>.Continuation!
        samples = AsyncStream(bufferingPolicy: .bufferingOldest(128)) { saved = $0 }
        continuation = saved
    }

    /// Creates the microphone converter once per session; the format must not change after.
    func attachMicrophone(format: AVAudioFormat) throws {
        lock.lock(); defer { lock.unlock() }
        if let normalizer {
            guard normalizer.inputFormat.isEqual(format) else {
                throw LiveCaptureError.message("Microphone audio format changed during capture")
            }
            return
        }
        normalizer = try AudioNormalizer(inputFormat: format)
        microphoneTimelineStart = nil
        microphoneOutputSampleCount = 0
        microphoneInputEndTime = nil
        microphoneHasSeenInput = false
        microphoneTimelineValid = true
    }

    func setMode(_ value: AudioSource, delayMicrophoneForReference: Bool? = nil) {
        lock.lock(); defer { lock.unlock() }
        let nextDelay = delayMicrophoneForReference ?? self.delayMicrophoneForReference
        if let pendingMicrophone,
           (mode != .microphoneAndSystem || value != .microphoneAndSystem || !nextDelay) {
            yield(.microphone, pendingMicrophone.samples, at: pendingMicrophone.captureTime,
                  voiceSequence: pendingMicrophone.voiceSequence)
            self.pendingMicrophone = nil
        }
        mode = value
        self.delayMicrophoneForReference = nextDelay
    }

    func append(_ buffer: AVAudioPCMBuffer, captureTime: TimeInterval? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard storedFailure == nil, let normalizer else { return }
        do {
            let packetStartOffset = microphoneOutputSampleCount
            let microphone = try normalizer.append(buffer)
            let packetTime = microphoneCaptureTime(
                inputTime: captureTime,
                frameCount: Int(buffer.frameLength),
                sampleRate: buffer.format.sampleRate,
                outputSampleOffset: packetStartOffset)
            microphoneOutputSampleCount += microphone.count
            guard !microphone.isEmpty else { return }
            let voiceSequence = recordMicrophoneVoice(microphone)
            switch mode {
            case .microphone: yield(.microphone, microphone, at: packetTime, voiceSequence: voiceSequence)
            case .microphoneAndSystem:
                if delayMicrophoneForReference {
                    if let pendingMicrophone {
                        yield(.microphone, pendingMicrophone.samples, at: pendingMicrophone.captureTime,
                              voiceSequence: pendingMicrophone.voiceSequence)
                    }
                    pendingMicrophone = (microphone, packetTime, voiceSequence)
                } else {
                    yield(.microphone, microphone, at: packetTime, voiceSequence: voiceSequence)
                }
            case .system: break
            }
        } catch { storedFailure = error; continuation.finish() }
    }

    func appendSystem(_ data: [Float], captureTime: TimeInterval? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard storedFailure == nil, !data.isEmpty else { return }
        switch mode {
        case .system: yield(.system, data, at: captureTime)
        case .microphoneAndSystem: yield(.system, data, at: captureTime)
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
            let tail = try normalizer?.finish() ?? []
            if let pendingMicrophone {
                yield(.microphone, pendingMicrophone.samples + tail, at: pendingMicrophone.captureTime,
                      voiceSequence: pendingMicrophone.voiceSequence)
                self.pendingMicrophone = nil
            } else if !tail.isEmpty {
                yield(.microphone, tail, at: nextMicrophoneOutputTime,
                      voiceSequence: recordMicrophoneVoice(tail))
            }
        } catch { storedFailure = error }
        continuation.finish()
    }

    private func microphoneCaptureTime(
        inputTime: TimeInterval?, frameCount: Int, sampleRate: Double, outputSampleOffset: Int
    ) -> TimeInterval? {
        guard let inputTime, inputTime.isFinite, frameCount >= 0, sampleRate.isFinite, sampleRate > 0 else {
            microphoneTimelineValid = false
            microphoneHasSeenInput = true
            return nil
        }
        if let microphoneInputEndTime {
            let tolerance = 2 / sampleRate
            guard abs(inputTime - microphoneInputEndTime) <= tolerance else {
                microphoneTimelineValid = false
                return nil
            }
        } else if microphoneHasSeenInput || microphoneOutputSampleCount > 0 {
            // We cannot anchor already-emitted samples to a timestamp that arrived later.
            microphoneTimelineValid = false
        } else {
            microphoneTimelineStart = inputTime
        }
        microphoneHasSeenInput = true
        microphoneInputEndTime = inputTime + Double(frameCount) / sampleRate
        guard microphoneTimelineValid, let microphoneTimelineStart else { return nil }
        return microphoneTimelineStart + Double(outputSampleOffset) / AudioNormalizer.outputSampleRate
    }

    private func recordMicrophoneVoice(_ samples: [Float]) -> Int {
        guard !samples.isEmpty else { return voicePacketSequence }
        let rms = sqrt(samples.reduce(Float.zero) { $0 + $1 * $1 } / Float(samples.count))
        if rms >= 0.012 { voicePacketSequence += 1 }
        return voicePacketSequence
    }

    private var nextMicrophoneOutputTime: TimeInterval? {
        guard microphoneTimelineValid, let microphoneTimelineStart else { return nil }
        return microphoneTimelineStart + Double(microphoneOutputSampleCount) / AudioNormalizer.outputSampleRate
    }

    private func yield(_ track: AudioTrack, _ data: [Float], at captureTime: TimeInterval? = nil,
                       voiceSequence: Int? = nil) {
        guard !data.isEmpty else { return }
        let packet = LiveAudioPacket(track: track, samples: data, captureTime: captureTime,
                                     voiceSequence: voiceSequence ?? voicePacketSequence)
        if case .dropped = continuation.yield(packet) {
            storedFailure = LiveCaptureError.message(L("live.audio.overflow"))
            continuation.finish()
        }
    }
}
#endif
