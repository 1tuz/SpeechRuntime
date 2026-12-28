#if os(macOS)
import AVFoundation
import AppKit
import Combine
import Foundation
import Darwin
import os
import SpeechRuntimeCore
import SpeechTextTools

private let captureLog = Logger(subsystem: "com.speechruntime.app", category: "capture")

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
    /// Original recognizer output is independent of corrections and labels.
    var rawText: String { segments.map(\.rawText).joined(separator: "\n") }
    /// Finals in spoken order; `text` is their rendered join. Late ASR answers
    /// slot in by capture time instead of the order responses arrived.
    @Published private(set) var segments: [TranscriptSegment] = []
    /// Whether the shared dictionary is applied to this session, and how many
    /// replacements it has made so far.
    @Published private(set) var dictionaryEnabled = false
    @Published private(set) var replacementCount = 0
    @Published private(set) var reviewedEdits: [LiveDictionaryEdit] = []
    @Published private(set) var latencySamples = [FinalLatency]()
    @Published private(set) var untimedFinals = 0
    @Published private(set) var missedEvents = false

    func undoEdit(_ id: UUID) -> Bool {
        guard let edit = reviewedEdits.first(where: { $0.id == id }),
              let index = segments.firstIndex(where: { $0.id == edit.segmentID }),
              let updated = edit.applying(to: segments[index].text) else { return false }
        segments[index].text = updated
        let delta = (edit.from as NSString).length - edit.range.length
        reviewedEdits = reviewedEdits.compactMap { item in
            guard item.id != id else { return nil }
            guard item.segmentID == edit.segmentID else { return item }
            guard item.expectedText == edit.expectedText else { return item }
            var next = item
            if item.range.location >= NSMaxRange(edit.range) { next.range.location += delta }
            else if NSMaxRange(item.range) > edit.range.location { return nil }
            next.expectedText = updated
            return next
        }
        rebuildText()
        return true
    }

    private func rememberEdits(_ edits: [TextEdit], formatted: String, segmentID: Int) {
        var delta = 0
        var previousEnd = 0
        for edit in edits.sorted(by: { $0.start < $1.start }) {
            guard edit.start >= previousEnd, edit.start >= 0, edit.length >= 0 else { continue }
            let range = NSRange(location: edit.start + delta, length: (edit.to as NSString).length)
            if edit.reason == "dictionary alias", Range(range, in: formatted) != nil,
               (formatted as NSString).substring(with: range) == edit.to {
                reviewedEdits.append(LiveDictionaryEdit(segmentID: segmentID, range: range,
                                                from: edit.from, to: edit.to, expectedText: formatted))
            }
            previousEnd = edit.start + edit.length
            delta += (edit.to as NSString).length - edit.length
        }
    }
    /// Applied at once, also in the middle of a session.
    @Published var audioSource: AudioSource { didSet { audioSourceChanged() } }

    /// Captures the selected segment and its local UTF-16 range before an async
    /// dictionary save. Global transcript offsets can change when late finals
    /// are inserted into spoken order while that save is in flight.
    func correctionAnchor(for range: NSRange) -> LiveTranscriptCorrectionAnchor? {
        var pieces: [String] = []
        var separators: [String] = []
        for index in segments.indices {
            pieces.append(renderedSegment(at: index))
            if index < segments.count - 1 { separators.append(separatorBetween(index, index + 1)) }
        }
        return LiveTranscriptCorrectionAnchor.resolve(range: range, segments: segments,
                                                      renderedPieces: pieces, separators: separators)
    }

    /// Applies a reviewed correction to its captured segment, independent of
    /// later segment insertions or reordering.
    func applyCorrection(_ correction: LiveTranscriptCorrection,
                         anchoredTo anchor: LiveTranscriptCorrectionAnchor) -> Bool {
        guard anchor.original == correction.original,
              LiveTranscriptCorrectionAnchor.apply(correction, anchor: anchor, to: &segments) else { return false }
        reviewedEdits.removeAll { $0.segmentID == anchor.segmentID }
        rebuildText()
        return true
    }

    /// Convenience for synchronous callers that have not crossed an async
    /// boundary. UI correction flows should capture the anchor before saving.
    func applyCorrection(_ correction: LiveTranscriptCorrection) -> Bool {
        guard let anchor = correctionAnchor(for: correction.range) else { return false }
        return applyCorrection(correction, anchoredTo: anchor)
    }
    @Published private(set) var errorMessage: String?
    @Published private(set) var warningMessage: String?
    @Published private(set) var audioLevel: Float = 0
    @Published private(set) var capturedAudio = false
    @Published private(set) var lastFinalLatencyMs: Int?
    private var captureWarning: String?
    private var sentSamples: [AudioTrack: Int] = [:]
    private var speechTracks: Set<AudioTrack> = []
    @Published private(set) var sourceSwitchInFlight = false
    private var sourceSwitchTask: Task<Void, Never>?
    private var sourceSwitchTarget: AudioSource?

    /// Explicit microphone choice for dictation. `nil` follows the system default
    /// input, exactly like the pre-picker behavior; the choice persists across
    /// sessions by `AVCaptureDevice.uniqueID`, which survives renames.
    @Published private(set) var microphoneDevices: [MicrophoneDeviceDescriptor] = []
    @Published var selectedMicrophoneDeviceID: String? {
        didSet {
            guard oldValue != selectedMicrophoneDeviceID else { return }
            UserDefaults.standard.set(selectedMicrophoneDeviceID, forKey: "liveMicrophoneDeviceID")
            microphoneDeviceChanged()
        }
    }
    @Published private(set) var microphoneDeviceMissing = false
    private var deviceCapture: MicrophoneDeviceCapture?
    /// When the current silence-diagnostics window started; every input restart
    /// (source switch, device or processing change, warning recovery) reopens it,
    /// so stale warnings never outlive the input that caused them.
    private var signalDiagnosticsStartedAt: TimeInterval = 0
    private var signalWarningShown = false

    func reportStartFailure(_ message: String) {
        guard !isStarting, !isRecording, !isStopping else { return }
        errorMessage = message
    }

    func dismissErrorMessage() { errorMessage = nil }
    func dismissWarningMessage() { warningMessage = nil }

    /// One exclusive microphone input mode: raw signal or macOS Voice Processing.
    /// "none" stays the safe default until the Apple path is validated on real
    /// call audio.
    @Published var micProcessing: MicrophoneProcessingMode {
        didSet {
            UserDefaults.standard.set(micProcessing.rawValue, forKey: "liveMicProcessing")
            guard oldValue != micProcessing else { return }
            // Voice processing is baked into the engine's input node, so the
            // change only takes effect on a rebuilt input; a live session
            // restarts its microphone through the same guarded path as a source
            // switch instead of silently keeping the old mode.
            microphoneInputDefinitionChanged()
        }
    }
    /// Ask Smart Turn after an energy-detected microphone pause. Disabled by default.
    @Published var smartTurnEnabled: Bool {
        didSet {
            UserDefaults.standard.set(smartTurnEnabled, forKey: "liveSmartTurnEnabled")
            if oldValue != smartTurnEnabled { smartTurnAudioGeneration += 1 }
        }
    }
    @Published var nemotronEnabled: Bool {
        didSet { UserDefaults.standard.set(nemotronEnabled, forKey: "liveNemotronEnabled") }
    }
    @Published private(set) var isRecording = false
    @Published private(set) var isStopping = false
    @Published private(set) var isStarting = false
    @Published private(set) var startupStatusKey = "live.starting"

    private var engine: AVAudioEngine?
    private var microphoneEngineObserver: NSObjectProtocol?
    private var microphoneEngineNeedsRestart = false
    /// The processing mode the running engine input was built with; a change
    /// requires the node rebuild handled in `startAudioSources`.
    private var activeMicProcessing: MicrophoneProcessingMode = .none
    private var capture: LiveAudioCapture?
    private var systemCapture: SystemAudioCapture?
    private var streamAPI: RuntimeClient?
    private var streamModel: String?
    private var paragraphPauseMs: UInt64 = 2_000
    private var nemotronSessionEnabled = false
    private var streamingSpeakerTimeline = StreamingSpeakerTimeline()
    private var streamingDiarizationDone = false
    private var streamingDiarizationActive = false
    private var liveDiarizationTask: Task<Void, Never>?
    private var lastLiveDiarizationSampleCount = 0
    private var systemRecordingPCM = Data()
    private var systemRecordingTooLong = false
    private static let maximumSystemRecordingBytes = 35 * 60 * 16_000 * MemoryLayout<Int16>.size
    private var streamIDs: [AudioTrack: String] = [:]
    private var streamCursors: [AudioTrack: Int] = [:]
    private var transcriptSources: Set<AudioTrack> = []
    /// Maps each stream's VAD sample offsets to the shared capture clock.
    private var trackTimelines: [AudioTrack: AudioTimelineMap] = [:]
    private var segmentCounter = 0
    /// The last source whose inputs started; a failed switch returns to it.
    private var appliedSource: AudioSource?
    private var task: Task<Void, Never>?
    @Published var previewEnabled = false
    @Published private(set) var draftText: String?
    private var draftWindow = DraftWindow()
    private var draftTask: Task<Void, Never>?

    private func clearDraft() {
        draftTask?.cancel()
        draftTask = nil
        draftText = nil
        draftWindow = DraftWindow()
    }

    private func preview(_ pcm: [Float], model: String, api: RuntimeClient) {
        guard previewEnabled, isRecording, audioSource == .microphone,
              let samples = draftWindow.append(pcm, busy: draftTask != nil) else { return }
        // A separate batch request cannot change the live decoder or its event cursor.
        draftTask = Task { [weak self] in
            do {
                let response = try await api.transcribe(wav: Audio.wav16(samples: samples, sampleRate: 16_000), model: model)
                guard !Task.isCancelled else { return }
                self?.draftText = response["text"] as? String
            } catch {
                guard !Task.isCancelled else { return }
                self?.draftText = L("review59.unavailable")
            }
            self?.draftTask = nil
        }
    }

    private var generation = 0
    private var awaitingPermission = false
    private var sourceSwitchError = false
    private var restoringAudioSource = false
    private var smartTurnFailed = false
    private var smartTurnAudioGeneration = 0
    private var smartTurnRequestInFlight = false

    init() {
        audioSource = AudioSource(rawValue: UserDefaults.standard.string(forKey: "liveAudioSource") ?? "") ?? .microphone
        if let raw = UserDefaults.standard.string(forKey: "liveMicProcessing"),
           let mode = MicrophoneProcessingMode(rawValue: raw) {
            micProcessing = mode
        } else {
            micProcessing = .none
        }
        smartTurnEnabled = UserDefaults.standard.bool(forKey: "liveSmartTurnEnabled")
        nemotronEnabled = UserDefaults.standard.bool(forKey: "liveNemotronEnabled")
        // Follow the current macOS input, including headsets connected later.
        UserDefaults.standard.removeObject(forKey: "liveMicrophoneDeviceID")
        refreshMicrophoneDevices()
    }

    /// Re-enumerates recordable microphones and re-checks that a persisted
    /// selection still names a connected device.
    func refreshMicrophoneDevices() {
        let (devices, _) = MicrophoneDevices.available()
        microphoneDevices = devices
        microphoneDeviceMissing = selectedMicrophoneDeviceID.map { id in
            !devices.contains { $0.id == id }
        } ?? false
    }

    /// The device to capture from, or `nil` for the system default. A selection
    /// whose device vanished falls back to the default instead of failing.
    private var effectiveMicrophoneDeviceID: String? {
        guard let id = selectedMicrophoneDeviceID, !microphoneDeviceMissing else { return nil }
        return id
    }

    /// Name for diagnostics: what is actually being captured right now.
    private var currentMicrophoneName: String? {
        if let id = effectiveMicrophoneDeviceID {
            return microphoneDevices.first { $0.id == id }?.name ?? id
        }
        return AVCaptureDevice.default(for: .audio)?.localizedName
    }

    private func microphoneDeviceChanged() {
        refreshMicrophoneDevices()
        microphoneInputDefinitionChanged()
    }

    /// The physical input definition changed mid-session (device or processing
    /// mode); rebuild the microphone input through the source-switch machinery,
    /// which already handles generation guards, partial failure and cleanup.
    private func microphoneInputDefinitionChanged() {
        guard isRecording, !isStopping, !isStarting, capture != nil else { return }
        if sourceSwitchInFlight {
            // A switch is already rebuilding the inputs; it will pick up the new
            // device/mode when it restarts the microphone.
            return
        }
        beginSourceSwitch()
        resetSignalDiagnostics()
    }

    /// Reopens the silence-diagnostics window and drops a stale capture warning.
    private func resetSignalDiagnostics() {
        signalDiagnosticsStartedAt = ProcessInfo.processInfo.systemUptime
        signalWarningShown = false
        if warningMessage == captureWarning {
            warningMessage = nil
            captureWarning = nil
        }
    }

    /// Names the microphone actually captured from when the session uses one;
    /// a system-only session keeps the generic wording.
    private func silentAudioMessage() -> String {
        if audioSource.usesMicrophone, let name = currentMicrophoneName, !name.isEmpty {
            return String(format: L("live.error.silentAudio.device"), name)
        }
        return L("live.error.silentAudio")
    }

    func start(model: String, normalize: Bool, cleanup: Bool = true, paragraphPauseMs: UInt64 = 2_000) {
        guard !isStarting, !isRecording, !isStopping else { return }
        if !text.isEmpty && !LiveTranscriptFiles.confirmNewSession(text: text) { return }
        isStarting = true
        audioLevel = 0
        capturedAudio = false
        lastFinalLatencyMs = nil
        latencySamples = []
        untimedFinals = 0
        reviewedEdits = []
        missedEvents = false
        captureWarning = nil
        signalDiagnosticsStartedAt = ProcessInfo.processInfo.systemUptime
        signalWarningShown = false
        refreshMicrophoneDevices()
        sentSamples = [:]
        speechTracks = []
        sourceSwitchInFlight = false
        sourceSwitchTask = nil
        sourceSwitchTarget = nil
        text = ""
        segments = []
        segmentCounter = 0
        trackTimelines = [:]
        dictionaryEnabled = normalize
        self.paragraphPauseMs = paragraphPauseMs
        // The user may switch to a system-audio source during this session.
        nemotronSessionEnabled = nemotronEnabled
        streamingSpeakerTimeline = StreamingSpeakerTimeline()
        streamingDiarizationDone = false
        streamingDiarizationActive = false
        liveDiarizationTask = nil
        lastLiveDiarizationSampleCount = 0
        systemRecordingPCM.removeAll(keepingCapacity: false)
        systemRecordingTooLong = false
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
        streamModel = model
        generation += 1
        let currentGeneration = generation
        awaitingPermission = audioSource.usesMicrophone
        startupStatusKey = awaitingPermission ? "live.starting.permission" : "live.starting.model"
        task = Task { [weak self] in
            guard let self else { return }
            var client: RuntimeClient?
            var streamsEnded = false
            do {
                // Microphone permission is asked only when the selected source uses it;
                // macOS asks for system audio permission when that capture starts.
                if audioSource.usesMicrophone {
                    captureLog.info("Requesting microphone permission")
                    guard await AVCaptureDevice.requestAccess(for: .audio) else {
                        throw LiveCaptureError.message(L("live.microphone.denied"))
                    }
                }
                try Task.checkCancellation()
                self.awaitingPermission = false
                self.startupStatusKey = "live.starting.model"
                let opener = try RuntimeClient.local(requestTimeout: 120, resourceTimeout: 120)
                let api = try RuntimeClient.local(requestTimeout: 30, resourceTimeout: 45)
                let formattingAPI = RuntimeAPI(endpoint: api.baseURL)
                let diarizationAPI = RuntimeAPI(endpoint: api.baseURL)
                client = api
                self.streamAPI = opener
                captureLog.info("Opening recognition stream")
                try await self.ensureStreams(for: self.audioSource)
                self.startupStatusKey = "live.starting.audio"
                captureLog.info("Recognition stream opened; starting audio inputs")
                try Task.checkCancellation()
                let capture = LiveAudioCapture(mode: audioSource)
                self.capture = capture
                try await self.startAudioSources(capture)
                try Task.checkCancellation()
                self.resetSignalDiagnostics()
                self.isStarting = false
                self.isRecording = true
                @MainActor func drain(_ track: AudioTrack, _ wait: Double) async throws -> Bool {
                    guard let id = self.streamIDs[track] else { return true }
                    let cursor = self.streamCursors[track, default: 0]
                    let response = try await api.events(stream: id, since: cursor, wait: wait)
                    guard self.generation == currentGeneration else { throw CancellationError() }
                    let missed = response["missed_events"] as? Bool ?? false
                    let first = response["first_available"] as? Int ?? cursor
                    guard !missed || first > cursor else { throw LiveCaptureError.message(L("live.error.events")) }
                    let effectiveCursor = missed ? first : cursor
                    if missed { self.missedEvents = true }
                    guard let next = response["next"] as? Int, next >= effectiveCursor,
                          let events = response["events"] as? [[String: Any]],
                          let ended = response["ended"] as? Bool,
                          next - effectiveCursor == events.count else {
                        throw LiveCaptureError.message(L("live.error.events"))
                    }
                    for event in events {
                        guard let name = event["event"] as? String,
                              let data = event["data"] as? [String: Any] else {
                            throw LiveCaptureError.message(L("live.error.events"))
                        }
                        if name == "error" || name == "cancelled" {
                            throw LiveCaptureError.message(data["message"] as? String ?? L("live.error.events"))
                        }
                        if track == .system, name == "speaker_turn" {
                            guard let speaker = data["speaker"] as? Int,
                                  let start = data["start_ms"] as? Int,
                                  let end = data["end_ms"] as? Int,
                                  self.streamingSpeakerTimeline.append(speaker: speaker, startMs: start, endMs: end) else {
                                self.warningMessage = String(format: L("live.nemotron.unavailable"), L("live.nemotron.invalidTiming"))
                                continue
                            }
                            self.updateStreamingSpeakerLabels()
                            continue
                        }
                        if track == .system, name == "diarization_done" {
                            self.streamingDiarizationDone = true
                            continue
                        }
                        if track == .system, name == "diarization_error" {
                            self.streamingDiarizationDone = true
                            self.streamingDiarizationActive = false
                            self.warningMessage = String(format: L("live.nemotron.unavailable"), data["message"] as? String ?? L("live.error.events"))
                            continue
                        }
                        if name == "speech_start" { self.speechTracks.insert(track) }
                        if name == "speech_start" || name == "final" {
                            captureLog.info("Recognition event track=\(track.rawValue, privacy: .public) type=\(name, privacy: .public)")
                        }
                        guard name == "final" else { continue }
                        if track == .microphone { self.clearDraft() }
                        guard let raw = data["text"] as? String else {
                            throw LiveCaptureError.message(L("live.error.events"))
                        }
                        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                        self.speechTracks.insert(track)
                        // Measure suspicious short turns without dropping genuine English.
                        let diagnostic = TranscriptFormattingSegment(rawText: raw, source: track.sourceTag,
                            streamID: id, speechStartMs: data["speech_start_ms"] as? UInt64,
                            lastVoiceMs: data["last_voice_ms"] as? UInt64)
                        if TranscriptPresentation.isShortLatinTurn(diagnostic) {
                            captureLog.info("Short Latin ASR final track=\(track.rawValue, privacy: .public); retained verbatim")
                        }
                        // Publish the recognized text before optional remote formatting.
                        let segmentID = self.segmentCounter
                        self.append(raw, rawText: raw, from: track, streamID: id,
                                    speechStartMs: data["speech_start_ms"] as? UInt64,
                                    lastVoiceMs: data["last_voice_ms"] as? UInt64,
                                    endReason: data["end_reason"] as? String,
                                    speakerID: data["speaker_id"] as? String)
                        if track == .system {
                            self.scheduleLiveNemotronUpdate(using: diarizationAPI,
                                                            generation: currentGeneration)
                        }
                        self.recordFinalLatency(track: track, event: data)
                        if normalize || cleanup {
                            do {
                                let formatting = try await formattingAPI.formatText(raw, segments: [
                                    TranscriptFormattingSegment(rawText: raw,
                                        source: track.sourceTag, streamID: id,
                                        speechStartMs: data["speech_start_ms"] as? UInt64,
                                        lastVoiceMs: data["last_voice_ms"] as? UInt64,
                                        endReason: data["end_reason"] as? String,
                                        speakerID: data["speaker_id"] as? String)
                                ], cleanup: cleanup, paragraphPauseMs: paragraphPauseMs,
                                   applyDictionary: normalize)
                                if !formatting.warnings.isEmpty {
                                    self.warningMessage = formatting.warnings.joined(separator: "\n")
                                }
                                guard formatting.rawText == raw,
                                      !formatting.formattedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                                    throw LiveCaptureError.message(L("live.error.format"))
                                }
                                if self.generation == currentGeneration,
                                   let index = self.segments.firstIndex(where: { $0.id == segmentID }),
                                   self.segments[index].text == raw {
                                    self.segments[index].text = formatting.formattedText
                                    self.rememberEdits(formatting.edits, formatted: formatting.formattedText, segmentID: segmentID)
                                    self.rebuildText()
                                    self.replacementCount += formatting.edits.filter { $0.reason == "dictionary alias" }.count
                                }
                            } catch {
                                if !Task.isCancelled { self.warningMessage = error.localizedDescription }
                            }
                        }
                    }
                    self.streamCursors[track] = next
                    return ended
                }
                // Poll independently of the input tap. A stopped or silent microphone
                // must not prevent delivery of an ASR final already queued by the worker.
                let poller = Task { @MainActor in
                    do {
                        while !Task.isCancelled, self.generation == currentGeneration {
                            let elapsed = ProcessInfo.processInfo.systemUptime - self.signalDiagnosticsStartedAt
                            let stats = capture.signalSnapshot()
                            let missingTrack = Self.tracks(for: self.audioSource).first {
                                capture.signalSnapshot(for: $0).packets == 0
                            }
                            self.audioLevel = stats.level
                            self.capturedAudio = stats.packets > 0
                            if elapsed >= 4, !self.signalWarningShown, let missingTrack {
                                self.captureWarning = L(missingTrack == .microphone ? "live.error.noMicrophoneAudio" : "live.error.noSystemAudio")
                                self.warningMessage = self.captureWarning
                                self.signalWarningShown = true
                            } else if elapsed >= 8, !self.signalWarningShown, stats.peak < 0.0001,
                                      self.micProcessing != .appleVoice || self.effectiveMicrophoneDeviceID != nil {
                                // Apple Voice Processing gates its default-device output to digital
                                // silence in a quiet room; that is expected behavior, not a fault.
                                self.captureWarning = self.silentAudioMessage()
                                self.warningMessage = self.captureWarning
                                self.signalWarningShown = true
                            } else if self.captureWarning != nil, missingTrack == nil, stats.packets > 0, stats.peak >= 0.0001,
                                      self.warningMessage == self.captureWarning {
                                self.warningMessage = nil
                                self.captureWarning = nil
                                // Signal recovered: watch the input anew so a later dropout
                                // can warn again instead of staying silent forever.
                                self.signalDiagnosticsStartedAt = ProcessInfo.processInfo.systemUptime
                                self.signalWarningShown = false
                            }
                            let singleStream = self.streamIDs.count == 1
                            for track in AudioTrack.allCases where self.streamIDs[track] != nil {
                                let ended = try await drain(track, singleStream ? 0.15 : 0)
                                if ended, self.isRecording, !self.isStopping {
                                    throw LiveCaptureError.message(L("live.error.endedEarly"))
                                }
                            }
                            if !singleStream {
                                try await Task.sleep(nanoseconds: 150_000_000)
                            }
                        }
                    } catch {
                        if !Task.isCancelled, self.generation == currentGeneration { capture.fail(error) }
                    }
                }
                defer { poller.cancel() }
                var sequences: [String: Int] = [:]
                var pauseDetector = SmartTurnPauseDetector()
                do {
                for await packet in capture.samples {
                    try Task.checkCancellation()
                    if let failure = capture.failure { throw failure }
                    guard let id = self.streamIDs[packet.track] else {
                        throw LiveCaptureError.message(L("live.error.noStream"))
                    }
                    if !packet.samples.isEmpty {
                        // Register before awaiting the response: the independent
                        // poller can receive a final while this request is in flight.
                        self.trackTimelines[packet.track, default: AudioTimelineMap()].append(
                            startSample: self.sentSamples[packet.track, default: 0],
                            count: packet.samples.count, captureTime: packet.captureTime)
                        let number = sequences[id, default: 0]
                        let acknowledgement: [String: Any]
                        do {
                            acknowledgement = try await api.streamAudio(stream: id, pcm: packet.samples, sequence: number)
                        } catch RuntimeClient.Failure.transport(_) where number > 0 {
                            // Only retry once the daemon has explicitly acknowledged sequence support.
                            try Task.checkCancellation()
                            acknowledgement = try await api.streamAudio(stream: id, pcm: packet.samples, sequence: number)
                        }
                        if let ack = acknowledgement["ack"] as? Int {
                            guard ack == number else { throw LiveCaptureError.message(L("live.error.events")) }
                            sequences[id] = number + 1
                        } else if number > 0 { throw LiveCaptureError.message(L("live.error.events")) }
                        if packet.track == .microphone { self.preview(packet.samples, model: model, api: api) }
                        guard acknowledgement["stream"] as? String == id,
                              let total = acknowledgement["samples"] as? Int,
                              total >= self.sentSamples[packet.track, default: 0] else {
                            throw LiveCaptureError.message(L("live.error.events"))
                        }
                        self.sentSamples[packet.track] = total
                        if total == packet.samples.count || total / 16000 != (total - packet.samples.count) / 16000 {
                            captureLog.info("API audio track=\(packet.track.rawValue, privacy: .public) samples=\(total, privacy: .public)")
                        }
                        if packet.track == .system, self.nemotronSessionEnabled {
                            self.appendSystemRecording(packet.samples)
                            self.scheduleLiveNemotronUpdate(using: diarizationAPI,
                                                            generation: currentGeneration)
                        }
                    }
                    // Auto-completion is limited to microphone-only dictation. A pause
                    // in a meeting or system-audio track must not stop the whole session.
                    if self.smartTurnEnabled, self.audioSource == .microphone,
                       packet.track == .microphone, !self.smartTurnFailed {
                        switch pauseDetector.append(packet.samples) {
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
                }
                } catch {
                    poller.cancel()
                    await poller.value
                    throw error
                }
                poller.cancel()
                await poller.value
                try Task.checkCancellation()
                if let failure = capture.failure { throw failure }
                for id in self.streamIDs.values { _ = try await api.endStream(id) }
                let deadline = Date().addingTimeInterval(120)
                var ended = Set<AudioTrack>()
                while ended.count < self.streamIDs.count && Date() < deadline {
                    for track in AudioTrack.allCases where self.streamIDs[track] != nil && !ended.contains(track) {
                        if try await drain(track, 0.2) { ended.insert(track) }
                    }
                }
                guard ended.count == self.streamIDs.count else {
                    throw LiveCaptureError.message("Timed out waiting for the final transcript.")
                }
                if let liveDiarizationTask = self.liveDiarizationTask {
                    await liveDiarizationTask.value
                }
                self.streamingDiarizationActive = false
                if self.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let stats = capture.signalSnapshot()
                    if stats.packets == 0 || self.sentSamples.values.reduce(0, +) == 0 {
                        self.warningMessage = L("live.error.noAudio")
                    } else if stats.peak < 0.0001 {
                        self.warningMessage = self.silentAudioMessage()
                    } else if self.speechTracks.isEmpty {
                        self.warningMessage = L("live.error.noSpeech")
                    } else {
                        self.warningMessage = L("live.error.noFinal")
                    }
                }
                if self.nemotronSessionEnabled, !self.streamingDiarizationActive,
                   !self.systemRecordingPCM.isEmpty || self.systemRecordingTooLong {
                    do {
                        try await self.applyNemotronDiarization(using: diarizationAPI,
                                                                generation: currentGeneration,
                                                                phase: .final)
                    }
                    catch is LiveNemotronNoSpeakerTurns {
                        self.warningMessage = L("live.nemotron.noTurns")
                    }
                    catch {
                        self.warningMessage = String(format: L("live.nemotron.unavailable"), error.localizedDescription)
                    }
                }
                streamsEnded = true
            } catch is CancellationError {
                // Starting was cancelled by the user.
            } catch {
                if !Task.isCancelled && self.generation == currentGeneration {
                    captureLog.error("Capture failed: \(error.localizedDescription, privacy: .private)")
                    self.errorMessage = error.localizedDescription
                }
            }
            guard self.generation == currentGeneration else { return }
            if let liveDiarizationTask = self.liveDiarizationTask {
                liveDiarizationTask.cancel()
                await liveDiarizationTask.value
                self.liveDiarizationTask = nil
                self.streamingDiarizationActive = false
            }
            if let switching = self.sourceSwitchTask {
                switching.cancel()
                await switching.value
            }
            self.stopMicrophone()
            self.systemCapture?.stop()
            self.systemCapture = nil
            self.capture = nil
            self.appliedSource = nil
            if !streamsEnded, let client {
                for id in self.streamIDs.values { _ = try? await client.cancelStream(id) }
            }
            self.streamIDs = [:]
            self.streamCursors = [:]
            self.streamAPI = nil
            self.streamModel = nil
            self.nemotronSessionEnabled = false
            self.systemRecordingPCM.removeAll(keepingCapacity: false)
            self.systemRecordingTooLong = false
            self.audioLevel = 0
            self.sourceSwitchInFlight = false
            self.isStarting = false
            self.awaitingPermission = false
            self.clearDraft()
            self.isRecording = false
            self.isStopping = false
            self.task = nil
        }
    }

    func stop() {
        clearDraft()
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
        if let switching = sourceSwitchTask {
            switching.cancel()
            let stoppingGeneration = generation
            Task { @MainActor in
                await switching.value
                guard self.generation == stoppingGeneration, self.isStopping else { return }
                self.stopMicrophone()
                self.systemCapture?.stop(); self.systemCapture = nil
                self.capture?.finish()
            }
        } else {
            capture?.finish()
        }
    }

    /// Starts the inputs the selected source still lacks before stopping the
    /// others, so a failed switch never leaves the session without audio.
    private func startAudioSources(_ capture: LiveAudioCapture) async throws {
        if audioSource.usesMicrophone {
            // Reconcile a running microphone with the wanted input definition. New
            // inputs start below before old ones stop, mirroring how source
            // switches keep the session audible; only a same-node rebuild
            // (engine format change) must stop first.
            let wantedDeviceID = effectiveMicrophoneDeviceID
            if wantedDeviceID != nil, engine != nil {
                // The engine's input node follows the system default and cannot
                // serve an explicit device.
                stopMicrophone()
            } else if wantedDeviceID == nil, let current = deviceCapture {
                // Back to the system default (the engine path).
                current.stop(); deviceCapture = nil
            } else if wantedDeviceID != nil, let current = deviceCapture, current.deviceID != wantedDeviceID {
                current.stop(); deviceCapture = nil
            } else if wantedDeviceID == nil, engine != nil,
                      activeMicProcessing != micProcessing || microphoneEngineNeedsRestart {
                // Voice processing and the tap format are fixed when the input
                // node is created. Rebuild after a mode change or route change.
                stopMicrophone()
            }
        }
        if audioSource.usesMicrophone, engine == nil, deviceCapture == nil {
            if let deviceID = effectiveMicrophoneDeviceID {
                // An explicit device needs AVCaptureSession: the engine's input
                // node always follows the system default. Voice processing is an
                // engine feature and does not apply on this path; the picker
                // states that. A mid-session device change rebuilds the
                // converter instead of failing on the changed format.
                let deviceCapture = MicrophoneDeviceCapture(
                    deviceID: deviceID,
                    attach: { format in
                        do { try capture.attachMicrophone(format: format) }
                        catch { capture.resetMicrophoneConverter(format: format) }
                    },
                    handler: { buffer, time in capture.append(buffer, captureTime: time) },
                    failure: { capture.fail($0) })
                try await deviceCapture.start()
                if Task.isCancelled { deviceCapture.stop(); throw CancellationError() }
                self.deviceCapture = deviceCapture
                self.activeMicProcessing = .none
            } else {
                let engine = AVAudioEngine()
                let input = engine.inputNode
                var voiceProcessingEnabled = false
                if micProcessing == .appleVoice {
                    do {
                        _ = engine.mainMixerNode
                        // Voice processing must be enabled before the tap and before
                        // the working format is read: enabling it switches the input
                        // node to the voice-processing format.
                        try input.setVoiceProcessingEnabled(true)
                        input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
                        voiceProcessingEnabled = true
                    } catch {
                        // Explicit notice; capture continues with the raw signal.
                        warningMessage = L("live.mic-processing.apple-unavailable")
                    }
                }
                let format = input.outputFormat(forBus: 0)
                captureLog.info("Microphone input rate=\(format.sampleRate, privacy: .public) channels=\(format.channelCount, privacy: .public) voiceProcessing=\(voiceProcessingEnabled, privacy: .public)")
                guard format.sampleRate > 0, format.channelCount > 0 else {
                    throw LiveCaptureError.message(L("live.microphone.missing"))
                }
                try capture.attachMicrophone(format: format, voiceProcessing: voiceProcessingEnabled)
                input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, when in
                    if !buffer.format.isEqual(format) {
                        capture.resetMicrophoneConverter(format: buffer.format)
                    }
                    let captureTime = when.isHostTimeValid
                        ? AVAudioTime.seconds(forHostTime: when.hostTime)
                        : nil
                    capture.append(buffer, captureTime: captureTime)
                }
                engine.prepare()
                do { try engine.start() } catch { input.removeTap(onBus: 0); throw error }
                self.engine = engine
                self.activeMicProcessing = voiceProcessingEnabled ? .appleVoice : .none
                self.microphoneEngineNeedsRestart = false
                self.microphoneEngineObserver = NotificationCenter.default.addObserver(
                    forName: .AVAudioEngineConfigurationChange,
                    object: engine,
                    queue: .main
                ) { [weak self, engineID = ObjectIdentifier(engine)] _ in
                    Task { @MainActor [weak self, engineID] in
                        guard let self, self.engine.map(ObjectIdentifier.init) == engineID,
                              self.audioSource.usesMicrophone, self.isRecording else { return }
                        // The default device can change while retaining the same format.
                        self.microphoneEngineNeedsRestart = true
                        if !self.sourceSwitchInFlight {
                            self.beginSourceSwitch()
                        }
                    }
                }
            }
        }
        if audioSource.usesSystem, systemCapture == nil {
            let system = SystemAudioCapture(handler: { samples, captureTime in
                capture.appendSystem(samples, captureTime: captureTime)
            }, failure: { capture.fail($0) })
            try await system.start()
            if Task.isCancelled { system.stop(); throw CancellationError() }
            systemCapture = system
        }
        capture.setMode(audioSource)
        if !audioSource.usesMicrophone { stopMicrophone() }
        if !audioSource.usesSystem { systemCapture?.stop(); systemCapture = nil }
        appliedSource = audioSource
    }

    private func stopMicrophone() {
        if let microphoneEngineObserver {
            NotificationCenter.default.removeObserver(microphoneEngineObserver)
            self.microphoneEngineObserver = nil
        }
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        microphoneEngineNeedsRestart = false
        activeMicProcessing = .none
        deviceCapture?.stop()
        deviceCapture = nil
    }

    private func audioSourceChanged() {
        clearDraft()
        UserDefaults.standard.set(audioSource.rawValue, forKey: "liveAudioSource")
        smartTurnAudioGeneration += 1
        guard !restoringAudioSource else { return }
        guard isRecording, capture != nil else { return }
        if sourceSwitchInFlight {
            if let target = sourceSwitchTarget, target != audioSource {
                restoringAudioSource = true; audioSource = target; restoringAudioSource = false
            }
            return
        }
        beginSourceSwitch()
    }

    /// Launches the guarded input-restart task shared by source switches and
    /// mid-session device/processing changes. The task stops the inputs the
    /// target no longer needs, starts the ones it lacks and restores the
    /// previous source when the new one fails.
    private func beginSourceSwitch() {
        sourceSwitchInFlight = true
        sourceSwitchTarget = audioSource
        let switchGeneration = generation
        let target = audioSource
        sourceSwitchTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.generation == switchGeneration {
                    self.sourceSwitchInFlight = false
                    self.sourceSwitchTarget = nil
                    self.sourceSwitchTask = nil
                    if self.microphoneEngineNeedsRestart, self.isRecording,
                       self.audioSource.usesMicrophone {
                        self.beginSourceSwitch()
                    }
                }
            }
            guard self.generation == switchGeneration, self.isRecording else { return }
            do {
                if self.audioSource.usesMicrophone, self.engine == nil, self.deviceCapture == nil {
                    guard await AVCaptureDevice.requestAccess(for: .audio) else {
                        throw LiveCaptureError.message(L("live.microphone.denied"))
                    }
                }
                try Task.checkCancellation()
                try await self.ensureStreams(for: target)
                try Task.checkCancellation()
                guard self.generation == switchGeneration, self.isRecording, let capture = self.capture else { return }
                try await self.startAudioSources(capture)
                if self.sourceSwitchError {
                    self.errorMessage = nil
                    self.sourceSwitchError = false
                }
                // A restarted input reopens the silence-diagnostics window.
                self.resetSignalDiagnostics()
            } catch {
                guard !Task.isCancelled, self.generation == switchGeneration, self.isRecording else { return }
                self.errorMessage = error.localizedDescription
                self.sourceSwitchError = true
                // Keep transcribing from the inputs that already work; discard an
                // input that was started by the failed switch but never applied.
                if let previous = self.appliedSource, previous != self.audioSource {
                    if !previous.usesMicrophone { self.stopMicrophone() }
                    if !previous.usesSystem { self.systemCapture?.stop(); self.systemCapture = nil }
                    self.restoringAudioSource = true
                    self.audioSource = previous
                    self.restoringAudioSource = false
                }
            }
        }
    }

    /// Uses each utterance's VAD offsets, not the current audio head when an
    /// asynchronous final happens to arrive.
    private func append(_ value: String, rawText: String, from track: AudioTrack, streamID: String,
                        speechStartMs: UInt64?, lastVoiceMs: UInt64?, endReason: String?, speakerID: String?) {
        guard !value.isEmpty else { return }
        transcriptSources.insert(track)
        let timeline = trackTimelines[track]
        let start = speechStartMs.flatMap { timeline?.time(atMilliseconds: $0) }
        let end = lastVoiceMs.flatMap { timeline?.time(atMilliseconds: $0) }
        if start == nil {
            captureLog.info("Transcript timing unavailable track=\(track.rawValue, privacy: .public)")
        }
        let liveSpeaker: String?
        if track == .system, let first = speechStartMs, let last = lastVoiceMs,
           first <= UInt64(Int.max), last <= UInt64(Int.max) {
            liveSpeaker = streamingSpeakerTimeline.speakerID(startMs: Int(first), endMs: Int(last))
        } else {
            liveSpeaker = nil
        }
        let segment = TranscriptSegment(id: segmentCounter, track: track, start: start, end: end,
                                        streamID: streamID, speechStartMs: speechStartMs,
                                        lastVoiceMs: lastVoiceMs, endReason: endReason,
                                        speakerID: liveSpeaker ?? speakerID, rawText: rawText, text: value)
        segmentCounter += 1
        segments.append(segment)
        segments = TranscriptSegment.inSpokenOrder(segments)
        rebuildText()
    }

    private func recordFinalLatency(track: AudioTrack, event: [String: Any]) {
        guard let lastVoiceMs = event["last_voice_ms"] as? UInt64,
              let voiceTime = trackTimelines[track]?.time(atMilliseconds: lastVoiceMs) else { untimedFinals += 1; return }
        let displayedAt = AVAudioTime.seconds(forHostTime: mach_absolute_time())
        let elapsed = (displayedAt - voiceTime) * 1_000
        guard elapsed.isFinite, elapsed >= 0, elapsed < 120_000 else { untimedFinals += 1; return }
        let totalMs = Int(elapsed.rounded())
        let endpointMs: Int
        if let detectedMs = event["detected_ms"] as? UInt64,
           detectedMs >= lastVoiceMs, detectedMs - lastVoiceMs <= UInt64(Int.max) {
            endpointMs = Int(detectedMs - lastVoiceMs)
        } else {
            endpointMs = 0
        }
        let queueMs = event["queue_ms"] as? Int ?? 0
        let asrMs = event["asr_ms"] as? Int ?? 0
        let deliveryMs = totalMs - endpointMs - queueMs - asrMs
        lastFinalLatencyMs = totalMs
        latencySamples.append(FinalLatency(total: totalMs, endpoint: event["detected_ms"] == nil ? nil : endpointMs,
                                          queue: event["queue_ms"] as? Int, asr: event["asr_ms"] as? Int))
        let diagnostics = PerformanceStore(directory: AppPaths.support.appendingPathComponent("Diagnostics"))
        if diagnostics.control().enabled {
            captureLog.notice("Dictation final latency track=\(track.rawValue, privacy: .public) total_ms=\(totalMs, privacy: .public) endpoint_ms=\(endpointMs, privacy: .public) queue_ms=\(queueMs, privacy: .public) asr_ms=\(asrMs, privacy: .public) delivery_ms=\(deliveryMs, privacy: .public)")
        }
    }

    /// Speaker events can follow a final transcript; update labels without
    /// changing text corrections or the established spoken order.
    private func updateStreamingSpeakerLabels(forSegmentIDs segmentIDs: Set<Int>? = nil) {
        var changed = false
        for index in segments.indices where segments[index].track == .system
            && (segmentIDs == nil || segmentIDs?.contains(segments[index].id) == true) {
            guard let first = segments[index].speechStartMs, let last = segments[index].lastVoiceMs,
                  first <= UInt64(Int.max), last <= UInt64(Int.max),
                  last > first else { continue }
            let speaker = streamingSpeakerTimeline.speakerID(startMs: Int(first), endMs: Int(last))
            if speaker != nil || segments[index].speakerID?.hasPrefix("remote:") == true,
               segments[index].speakerID != speaker {
                segments[index].speakerID = speaker
                changed = true
            }
        }
        if changed { rebuildText() }
    }

    private func label(for track: AudioTrack) -> String {
        track == .microphone ? L("live.track.me") : L("live.track.system")
    }

    private func renderedSegment(at index: Int) -> String {
        let segment = segments[index]
        func metadata(_ value: TranscriptSegment) -> TranscriptFormattingSegment {
            .init(rawText: value.rawText, source: value.track.sourceTag,
                  streamID: value.streamID, speechStartMs: value.speechStartMs,
                  lastVoiceMs: value.lastVoiceMs, endReason: value.endReason, speakerID: value.speakerID)
        }
        let previous = index > 0 ? metadata(segments[index - 1]) : nil
        let separator = index > 0 ? separatorBetween(index - 1, index) : ""
        guard TranscriptPresentation.needsLabel(previous: previous, current: metadata(segment), separator: separator) else {
            return segment.text
        }
        if segment.track == .system, let speakerID = segment.speakerID,
           speakerID.hasPrefix("remote:") {
            let number = String(speakerID.dropFirst("remote:".count))
            return String(format: L("live.nemotron.speaker"), number) + ": " + segment.text
        }
        guard transcriptSources.count > 1 else { return segment.text }
        return "\(label(for: segment.track)): \(segment.text)"
    }

    private func appendSystemRecording(_ samples: [Float]) {
        guard !systemRecordingTooLong else { return }
        let incomingBytes = samples.count * MemoryLayout<Int16>.size
        guard incomingBytes <= Self.maximumSystemRecordingBytes,
              systemRecordingPCM.count <= Self.maximumSystemRecordingBytes - incomingBytes else {
            systemRecordingTooLong = true
            systemRecordingPCM.removeAll(keepingCapacity: false)
            return
        }
        for sample in samples {
            let clamped = min(max(sample.isFinite ? sample : 0, -1), 1)
            var value = Int16((clamped * Float(Int16.max)).rounded()).littleEndian
            withUnsafeBytes(of: &value) { systemRecordingPCM.append(contentsOf: $0) }
        }
    }

    private func scheduleLiveNemotronUpdate(using api: RuntimeAPI, generation: Int) {
        guard isRecording, nemotronSessionEnabled, audioSource.usesSystem,
              !systemRecordingTooLong, liveDiarizationTask == nil,
              !systemRecordingPCM.isEmpty else { return }
        let latestSystemSpeechEnd = segments
            .filter { $0.track == .system }
            .compactMap(\.lastVoiceMs)
            .max()
        guard let latestSystemSpeechEnd,
              latestSystemSpeechEnd <= UInt64(Int.max / 16) else { return }
        let audioSamples = systemRecordingPCM.count / MemoryLayout<Int16>.size
        guard LiveNemotronCadence.shouldSchedule(
            audioSamples: audioSamples,
            latestSpeechEndSample: Int(latestSystemSpeechEnd) * 16,
            lastScheduledSample: lastLiveDiarizationSampleCount
        ) else { return }

        lastLiveDiarizationSampleCount = audioSamples
        streamingDiarizationActive = true
        liveDiarizationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.applyNemotronDiarization(using: api, generation: generation, phase: .live)
                guard self.generation == generation else { return }
                self.streamingDiarizationDone = true
            } catch is CancellationError {
                // Stop or a new capture superseded this snapshot.
            } catch is LiveNemotronNoSpeakerTurns {
                // Short or silent snapshots are common during live capture. The
                // next cadence retries without replacing the last useful labels.
            } catch {
                captureLog.error("Nemotron live snapshot failed; will retry after the next audio cadence")
            }
            guard self.generation == generation else { return }
            self.streamingDiarizationActive = false
            self.liveDiarizationTask = nil
            if self.isRecording {
                self.scheduleLiveNemotronUpdate(using: api, generation: generation)
            }
        }
    }

    private func applyNemotronDiarization(using api: RuntimeAPI, generation: Int,
                                          phase: LiveNemotronRetryPolicy.Phase) async throws {
        var stage = "input_validation"
        var responseTurnCount = -1
        var succeeded = false
        let phaseName = phase == .live ? "live" : "final"
        let audioSnapshot = Data(systemRecordingPCM)
        let systemSegmentSnapshot = segments.compactMap { segment -> (id: Int, startMs: UInt64?, endMs: UInt64?)? in
            guard segment.track == .system else { return nil }
            return (segment.id, segment.speechStartMs, segment.lastVoiceMs)
        }
        defer {
            // These diagnostics deliberately exclude PCM, recognized text, and
            // arbitrary daemon error strings. They identify the failing stage
            // while keeping the local capture private.
            if succeeded {
                captureLog.notice("Nemotron \(phaseName, privacy: .public) snapshot succeeded segments=\(systemSegmentSnapshot.count, privacy: .public) turns=\(responseTurnCount, privacy: .public) pcm_bytes=\(audioSnapshot.count, privacy: .public)")
            } else {
                captureLog.error("Nemotron \(phaseName, privacy: .public) snapshot failed stage=\(stage, privacy: .public) segments=\(systemSegmentSnapshot.count, privacy: .public) turns=\(responseTurnCount, privacy: .public) pcm_bytes=\(audioSnapshot.count, privacy: .public)")
            }
        }
        stage = "audio_limit"
        guard !systemRecordingTooLong else {
            throw LiveCaptureError.message(L("live.nemotron.tooLong"))
        }
        stage = "missing_audio_or_segments"
        guard !systemSegmentSnapshot.isEmpty, !audioSnapshot.isEmpty else {
            throw LiveCaptureError.message(L("live.nemotron.invalidTiming"))
        }
        stage = "speaker_timing"
        let latestSpeechEnd = systemSegmentSnapshot.compactMap(\.endMs).max()
        guard let latestSpeechEnd, latestSpeechEnd > 0,
              latestSpeechEnd <= UInt64(Int.max / 16),
              audioSnapshot.count / MemoryLayout<Int16>.size >= Int(latestSpeechEnd) * 16 else {
            throw LiveCaptureError.message(L("live.nemotron.invalidTiming"))
        }
        stage = "diarization_request"
        let turns = try await LiveNemotronRetryPolicy.run(phase: phase, perform: {
            guard self.generation == generation else { throw CancellationError() }
            return try await api.diarizationTurns(pcmS16le: audioSnapshot)
        }, wait: { nanoseconds in
            try await Task.sleep(nanoseconds: nanoseconds)
            guard self.generation == generation else { throw CancellationError() }
        }, onRetry: { attempt, delay in
            captureLog.info("Nemotron \(phaseName, privacy: .public) busy retry=\(attempt, privacy: .public) delay_ms=\(Int(delay * 1_000), privacy: .public)")
        })
        guard self.generation == generation else { throw CancellationError() }
        responseTurnCount = turns.count
        stage = "no_speaker_turns"
        guard !turns.isEmpty else { throw LiveNemotronNoSpeakerTurns() }

        stage = "turn_validation"
        var replacementTimeline = StreamingSpeakerTimeline()
        guard replacementTimeline.replace(remoteTurns: turns) else {
            throw LiveCaptureError.message(L("live.nemotron.invalidTiming"))
        }
        let mappedSegmentIDs = Set(systemSegmentSnapshot.compactMap { item -> Int? in
            guard let start = item.startMs, let end = item.endMs,
                  start <= UInt64(Int.max), end <= UInt64(Int.max),
                  replacementTimeline.speakerID(startMs: Int(start), endMs: Int(end)) != nil else { return nil }
            return item.id
        })
        guard !mappedSegmentIDs.isEmpty else {
            throw LiveCaptureError.message(L("live.nemotron.invalidTiming"))
        }
        guard self.generation == generation else { throw CancellationError() }
        streamingSpeakerTimeline = replacementTimeline
        updateStreamingSpeakerLabels(forSegmentIDs: mappedSegmentIDs)
        succeeded = true
    }

    private func separatorBetween(_ first: Int, _ second: Int) -> String {
        let a = segments[first], b = segments[second]
        let previous = TranscriptFormattingSegment(rawText: a.rawText, source: a.track.sourceTag,
            streamID: a.streamID, speechStartMs: a.speechStartMs, lastVoiceMs: a.lastVoiceMs,
            endReason: a.endReason, speakerID: a.speakerID)
        let current = TranscriptFormattingSegment(rawText: b.rawText, source: b.track.sourceTag,
            streamID: b.streamID, speechStartMs: b.speechStartMs, lastVoiceMs: b.lastVoiceMs,
            endReason: b.endReason, speakerID: b.speakerID)
        return TranscriptFormatter.separatorBefore(previous: previous, current: current,
            originalSeparator: " ", paragraphPauseMs: paragraphPauseMs).text
    }

    private func rebuildText() {
        var joined = ""
        for index in segments.indices {
            if index > 0 { joined += separatorBetween(index - 1, index) }
            joined += renderedSegment(at: index)
        }
        text = joined
    }

    private func ensureStreams(for source: AudioSource) async throws {
        guard let api = streamAPI, let model = streamModel else {
            throw LiveCaptureError.message(L("live.error.noStream"))
        }
        for track in Self.tracks(for: source) where streamIDs[track] == nil {
            let config = ["source": track.sourceTag]
            let opened = try await api.openStream(model: model, config: config)
            guard let id = opened["stream"] as? String, !id.isEmpty else {
                throw LiveCaptureError.message("The service did not return a stream identifier.")
            }
            streamIDs[track] = id
            streamCursors[track] = 0
            try Task.checkCancellation()
        }
    }

    private static func tracks(for source: AudioSource) -> [AudioTrack] {
        switch source {
        case .microphone: [.microphone]
        case .system: [.system]
        case .microphoneAndSystem: [.microphone, .system]
        }
    }
}

enum LiveNemotronReply {
    enum Issue: Error, Equatable {
        case noSpeakerTurns
        case invalidTiming
    }

    static func validate(_ reply: [String: Any], expectedSegmentCount: Int) -> Result<[[String: Any]], Issue> {
        guard let turns = reply["turns"] as? [[String: Any]] else { return .failure(.invalidTiming) }
        guard !turns.isEmpty else { return .failure(.noSpeakerTurns) }
        guard let annotated = reply["segments"] as? [[String: Any]],
              annotated.count == expectedSegmentCount,
              annotated.allSatisfy({ $0["source"] as? String == "system" }) else {
            return .failure(.invalidTiming)
        }
        return .success(annotated)
    }
}

struct LiveNemotronNoSpeakerTurns: Error {}

enum LiveNemotronCadence {
    static let firstAnalysisMinimumSamples = 5 * 16_000
    static let subsequentAnalysisIntervalSamples = 15 * 16_000

    static func shouldSchedule(audioSamples: Int, latestSpeechEndSample: Int,
                               lastScheduledSample: Int) -> Bool {
        guard audioSamples >= firstAnalysisMinimumSamples,
              audioSamples >= latestSpeechEndSample,
              lastScheduledSample >= 0,
              audioSamples >= lastScheduledSample else { return false }
        if lastScheduledSample == 0 { return true }
        return audioSamples - lastScheduledSample >= subsequentAnalysisIntervalSamples
    }
}

enum LiveNemotronRetryPolicy {
    enum Phase: Equatable {
        case live
        case final
    }

    static func delay(for error: Error, phase: Phase, retriesUsed: Int) -> TimeInterval? {
        guard error.localizedDescription.localizedCaseInsensitiveContains("diarization is already running") else {
            return nil
        }
        let delays: [TimeInterval] = phase == .live
            ? [0.5, 1]
            : [0.5, 1, 2, 4, 8, 12, 12, 12, 12, 12]
        guard delays.indices.contains(retriesUsed) else { return nil }
        return delays[retriesUsed]
    }

    static func run<Value>(phase: Phase,
                           perform: () async throws -> Value,
                           wait: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
                           onRetry: (Int, TimeInterval) -> Void = { _, _ in }) async throws -> Value {
        var retriesUsed = 0
        while true {
            do {
                return try await perform()
            } catch {
                guard let delay = delay(for: error, phase: phase, retriesUsed: retriesUsed) else {
                    throw error
                }
                onRetry(retriesUsed + 1, delay)
                retriesUsed += 1
                try await wait(UInt64(delay * 1_000_000_000))
            }
        }
    }
}

enum LiveCaptureError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(value) = self { return value }; return nil }
}

private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var littleEndian = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndian) { append(contentsOf: $0) }
    }
}

struct FinalLatency {
    let total: Int
    let endpoint: Int?
    let queue: Int?
    let asr: Int?

    static func summary(_ samples: [Self], untimed: Int) -> String {
        let sorted = samples.map(\.total).sorted()
        let count = sorted.count
        let missing = String(format: L("live59.untimed"), untimed)
        guard let maximum = sorted.last else { return missing }
        let median = (sorted[(count - 1) / 2] + sorted[count / 2]) / 2
        let p95 = sorted[Int(ceil(Double(count) * 0.95)) - 1]
        func mean(_ path: KeyPath<Self, Int?>) -> String {
            let values = samples.compactMap { $0[keyPath: path] }
            return values.isEmpty ? "—" : String(values.reduce(0, +) / values.count)
        }
        return [String(format: L("live59.latency.summary"), count, median, p95),
                String(format: L("live59.detail"), maximum, mean(\.endpoint), mean(\.queue), mean(\.asr)),
                missing].joined(separator: "\n")
    }
}

struct LiveDictionaryEdit: Identifiable {
    let id = UUID()
    let segmentID: Int
    var range: NSRange
    let from: String
    let to: String
    var expectedText: String

    func applying(to text: String) -> String? {
        guard text == expectedText, Range(range, in: text) != nil,
              (text as NSString).substring(with: range) == to else { return nil }
        return (text as NSString).replacingCharacters(in: range, with: from)
    }
}

/// Exclusive microphone input processing for live capture.
enum MicrophoneProcessingMode: String, CaseIterable {
    case none
    case appleVoice
}

/// One final utterance with its VAD bounds mapped to the shared host clock.
struct TranscriptSegment: Identifiable, Equatable {
    let id: Int
    let track: AudioTrack
    let start: TimeInterval?
    let end: TimeInterval?
    let streamID: String?
    let speechStartMs: UInt64?
    let lastVoiceMs: UInt64?
    let endReason: String?
    var speakerID: String?
    let rawText: String
    var text: String

    static func inSpokenOrder(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        // A missing host timestamp cannot be compared with the other track.
        // Keep arrival order for the whole session instead of moving every
        // timed microphone final ahead of an untimed system final.
        guard segments.allSatisfy({ $0.start != nil }) else {
            return segments.sorted { $0.id < $1.id }
        }
        return segments.sorted {
            $0.start == $1.start ? $0.id < $1.id : $0.start! < $1.start!
        }
    }
}

enum AudioTrack: String, CaseIterable, Hashable, Sendable {
    case microphone, system
    var sourceTag: String { self == .microphone ? "mic" : "system" }
}

/// Stable target for a reviewed correction while the rendered transcript can
/// shift as late ASR segments arrive. The local range remains UTF-16 for
/// compatibility with NSTextView selections.
struct LiveTranscriptCorrectionAnchor {
    let segmentID: Int
    let localRange: NSRange
    let original: String

    static func resolve(range: NSRange, segments: [TranscriptSegment],
                        renderedPieces: [String], separators: [String]) -> LiveTranscriptCorrectionAnchor? {
        guard segments.count == renderedPieces.count,
              separators.count == max(0, segments.count - 1) else { return nil }
        var offset = 0
        for index in segments.indices {
            let piece = renderedPieces[index] as NSString
            if range.location >= offset,
               range.location + range.length <= offset + piece.length {
                var local = range
                local.location -= offset + piece.length - (segments[index].text as NSString).length
                let text = segments[index].text as NSString
                guard local.location >= 0, local.location + local.length <= text.length,
                      Range(local, in: segments[index].text) != nil else { return nil }
                return LiveTranscriptCorrectionAnchor(segmentID: segments[index].id,
                                                      localRange: local,
                                                      original: text.substring(with: local))
            }
            offset += piece.length
            if index < separators.count { offset += (separators[index] as NSString).length }
        }
        return nil
    }

    static func apply(_ correction: LiveTranscriptCorrection, anchor: LiveTranscriptCorrectionAnchor,
                      to segments: inout [TranscriptSegment]) -> Bool {
        guard let index = segments.firstIndex(where: { $0.id == anchor.segmentID }) else { return false }
        let text = segments[index].text as NSString
        guard Range(anchor.localRange, in: segments[index].text) != nil,
              anchor.localRange.location + anchor.localRange.length <= text.length,
              text.substring(with: anchor.localRange) == anchor.original,
              anchor.original == correction.original else { return false }
        segments[index].text = text.replacingCharacters(in: anchor.localRange, with: correction.replacement)
        return true
    }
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
    private var microphoneVoiceProcessing = false
    private let lock = NSLock()
    private var storedFailure: Error?
    private var mode: AudioSource
    private var voicePacketSequence = 0
    private var packetCount = 0
    private var microphoneInputBuffers = 0
    private var lastLevel: Float = 0
    private var maximumLevel: Float = 0
    private var trackStats: [AudioTrack: (packets: Int, level: Float, peak: Float)] = [:]

    func signalSnapshot(for track: AudioTrack) -> (packets: Int, level: Float, peak: Float) {
        lock.lock(); defer { lock.unlock() }
        return trackStats[track] ?? (0, 0, 0)
    }

    func signalSnapshot() -> (packets: Int, level: Float, peak: Float) {
        lock.lock(); defer { lock.unlock() }
        return (packetCount, lastLevel, maximumLevel)
    }
    private var microphoneTimelineStart: TimeInterval?
    private var microphoneOutputSampleCount = 0
    private var microphoneInputEndTime: TimeInterval?
    private var microphoneHasSeenInput = false
    private var microphoneTimelineValid = true
    var failure: Error? { lock.lock(); defer { lock.unlock() }; return storedFailure }
    var latestVoicePacketSequence: Int { lock.lock(); defer { lock.unlock() }; return voicePacketSequence }

    init(mode: AudioSource) {
        self.mode = mode
        var saved: AsyncStream<LiveAudioPacket>.Continuation!
        samples = AsyncStream(bufferingPolicy: .bufferingOldest(128)) { saved = $0 }
        continuation = saved
    }

    /// Creates or rebuilds the microphone converter when the input format changes.
    func attachMicrophone(format: AVAudioFormat, voiceProcessing: Bool = false) throws {
        lock.lock(); defer { lock.unlock() }
        if let normalizer {
            if normalizer.inputFormat.isEqual(format), microphoneVoiceProcessing == voiceProcessing { return }
            microphoneTimelineValid = false
        }
        normalizer = try AudioNormalizer(inputFormat: format, inputChannel: voiceProcessing ? 0 : nil)
        microphoneVoiceProcessing = voiceProcessing
        microphoneTimelineStart = nil
        microphoneInputEndTime = nil
        microphoneHasSeenInput = false
        microphoneTimelineValid = microphoneOutputSampleCount == 0
    }

    /// Rebuilds the microphone converter after an in-session device switch
    /// changed the input format. The output-sample counter keeps the shared
    /// timeline monotonic; a fresh anchor cannot be derived for samples already
    /// emitted, so segment ordering degrades to arrival — never to a failure.
    func resetMicrophoneConverter(format: AVAudioFormat) {
        lock.lock(); defer { lock.unlock() }
        if normalizer?.inputFormat.isEqual(format) == true { return }
        let rebuilt: AudioNormalizer
        do { rebuilt = try AudioNormalizer(inputFormat: format, inputChannel: microphoneVoiceProcessing ? 0 : nil) }
        catch { storedFailure = error; continuation.finish(); return }
        normalizer = rebuilt
        microphoneTimelineStart = nil
        microphoneInputEndTime = nil
        microphoneHasSeenInput = false
        microphoneTimelineValid = microphoneOutputSampleCount == 0
    }

    func setMode(_ value: AudioSource) {
        lock.lock(); defer { lock.unlock() }
        if mode != value {
            trackStats.removeAll()
            packetCount = 0
            lastLevel = 0
            maximumLevel = 0
        }
        mode = value
    }

    func append(_ buffer: AVAudioPCMBuffer, captureTime: TimeInterval? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard storedFailure == nil, let normalizer else { return }
        microphoneInputBuffers += 1
        if microphoneInputBuffers == 1 || microphoneInputBuffers % 64 == 0 {
            let peak = buffer.floatChannelData.map { channel in
                (0..<Int(buffer.frameLength)).reduce(Float.zero) { max($0, abs(channel[0][$1])) }
            } ?? 0
            captureLog.info("Microphone tap buffers=\(self.microphoneInputBuffers, privacy: .public) frames=\(buffer.frameLength, privacy: .public) rate=\(buffer.format.sampleRate, privacy: .public) peak=\(peak, privacy: .public)")
        }
        do {
            let packetStartOffset = microphoneOutputSampleCount
            let microphone = try normalizer.append(buffer)
            let packetTime = microphoneCaptureTime(
                inputTime: captureTime,
                frameCount: Int(buffer.frameLength),
                sampleRate: buffer.format.sampleRate,
                outputSampleOffset: packetStartOffset)
            microphoneOutputSampleCount += microphone.count
            if microphoneInputBuffers == 1 || microphoneInputBuffers % 64 == 0 {
                captureLog.info("Normalizer output samples=\(self.microphoneOutputSampleCount, privacy: .public)")
            }
            guard !microphone.isEmpty else { return }
            let voiceSequence = recordMicrophoneVoice(microphone)
            switch mode {
            case .microphone: yield(.microphone, microphone, at: packetTime, voiceSequence: voiceSequence)
            case .microphoneAndSystem:
                yield(.microphone, microphone, at: packetTime, voiceSequence: voiceSequence)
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
            if !tail.isEmpty {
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
        packetCount += 1
        lastLevel = data.reduce(Float.zero) { max($0, $1.isFinite ? abs($1) : 0) }
        maximumLevel = max(maximumLevel, lastLevel)
        let previous = trackStats[track] ?? (packets: 0, level: Float.zero, peak: Float.zero)
        trackStats[track] = (previous.packets + 1, lastLevel, max(previous.peak, lastLevel))
        let packet = LiveAudioPacket(track: track, samples: data, captureTime: captureTime,
                                     voiceSequence: voiceSequence ?? voicePacketSequence)
        if case .dropped = continuation.yield(packet) {
            storedFailure = LiveCaptureError.message(L("live.audio.overflow"))
            continuation.finish()
        }
    }
}
#endif
