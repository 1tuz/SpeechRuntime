#if os(macOS)
import AppKit
import AVFoundation
import Combine
import Darwin
import Foundation
import SpeechRuntimeCore
import SpeechTextTools
import UserNotifications

struct FinderJob: Identifiable {
    enum State: Equatable { case queued, checkingService, loadingModel, decoding, transcribing, diarizing, normalizing, complete, completeWithWarning, failed, cancelled }
    let id: UUID
    let source: URL
    let model: String
    var normalizationOptions: FinderNormalizationOptions? = nil
    var progress: Double = 0
    var state: State = .queued
    var detail: String = ""
    var needsAccessHelp = false
    var scopeActive = false
    var readinessFailure = false

    @discardableResult
    mutating func snapshotNormalizationOptions(_ options: FinderNormalizationOptions) -> Bool {
        guard state == .queued, normalizationOptions == nil else { return false }
        normalizationOptions = options
        return true
    }
}

struct FinderNormalizationOptions: Equatable, Sendable {
    let enabled: Bool
    let cleanup: Bool
    let paragraphPauseMs: UInt64

    init(enabled: Bool, cleanup: Bool = true, paragraphPauseMs: UInt64 = 2_000) {
        self.enabled = enabled
        self.cleanup = enabled && cleanup
        self.paragraphPauseMs = paragraphPauseMs
    }

    static let disabled = Self(enabled: false, cleanup: false, paragraphPauseMs: 2_000)
}

/// Pure summary math behind the HUD panel; kept static so tests cover it
/// without instantiating AppKit windows.
enum FinderHUDMetrics {
    /// Jobs that still need work or are in flight; they keep the panel open.
    static let activeStates: Set<FinderJob.State> = [.queued, .checkingService, .loadingModel, .decoding, .transcribing, .diarizing, .normalizing]
    static let finishedStates: Set<FinderJob.State> = [.complete, .completeWithWarning, .failed, .cancelled]

    /// Finished jobs count fully, in-flight jobs by their own progress.
    static func summary(jobs: [FinderJob]) -> (completed: Int, total: Int, progress: Double) {
        let total = jobs.count
        guard total > 0 else { return (0, 0, 0) }
        let completed = jobs.filter { finishedStates.contains($0.state) }.count
        let activeProgress = jobs.filter { activeStates.contains($0.state) }
            .reduce(0.0) { $0 + min(max($1.progress, 0), 1) }
        return (completed, total, (Double(completed) + activeProgress) / Double(total))
    }

    /// Auto-dismiss only when everything is finished. Failed jobs keep the
    /// panel open so the user sees what went wrong.
    static func shouldAutoDismiss(jobs: [FinderJob]) -> Bool {
        guard !jobs.isEmpty, jobs.allSatisfy({ finishedStates.contains($0.state) }) else { return false }
        return !jobs.contains { $0.state == .failed }
    }

    static func hasProblems(jobs: [FinderJob]) -> Bool {
        jobs.contains { $0.state == .failed || $0.state == .cancelled }
    }

    /// Title key for the one summary notification sent when the whole queue
    /// drains: done for successes, failed when anything failed, nothing for
    /// an empty queue or a queue that was only ever cancelled.
    static func completionNotification(jobs: [FinderJob]) -> (titleKey: String?, failed: Int, completed: Int) {
        guard !jobs.isEmpty else { return (nil, 0, 0) }
        let failed = jobs.filter { $0.state == .failed }.count
        let completed = jobs.filter { $0.state == .complete || $0.state == .completeWithWarning }.count
        if failed > 0 { return ("finder.notification.failed", failed, completed) }
        guard completed > 0 else { return (nil, 0, 0) }
        return ("finder.notification.done", 0, completed)
    }
}

struct FinderNormalizationResponse: Sendable {
    let text: String
    let warnings: [String]
    /// Replacements made by dictionary rules; whitespace cleanup is not counted.
    var editCount: Int = 0

    init(text: String, warnings: [String], editCount: Int = 0) {
        self.text = text
        self.warnings = warnings
        self.editCount = editCount
    }

    init(_ result: TranscriptFormattingResult) {
        self.text = result.formattedText
        self.warnings = result.warnings
        self.editCount = result.edits.filter { $0.reason == "dictionary alias" }.count
    }
}

struct FinderOutputFailure: LocalizedError {
    let message: String
    let systemErrorCode: Int32
    var errorDescription: String? { message }
    var needsAccessHelp: Bool { Self.isPermissionDenied(systemErrorCode) }

    static func isPermissionDenied(_ code: Int32) -> Bool { code == EACCES || code == EPERM }
}

struct FinderFileAccessFailure: LocalizedError {
    let filename: String
    var errorDescription: String? { String(format: L("finder.error.access"), filename) }
}

struct FinderTranscriptAccumulator {
    private var chunks: [String] = []

    mutating func append(_ next: String) {
        let chunk = next.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !chunk.isEmpty else { return }
        chunks.append(chunk)
    }

    // Batch ASR replies have no word or pause timestamps. Keep each fixed
    // processing window readable as its own paragraph instead of presenting
    // a multi-hour recording as one line; this is a window boundary, not a
    // claim that the audio contained a pause.
    var text: String { chunks.joined(separator: "\n\n") }
}

struct FinderWindowBuffer {
    let windowFrames: Int
    let overlapFrames: Int
    private(set) var pending: [Float] = []

    mutating func append(_ samples: [Float]) { pending.append(contentsOf: samples) }
    mutating func takeReady() -> [Float]? {
        let capacity = windowFrames + overlapFrames
        guard pending.count > capacity else { return nil }
        let result = Array(pending.prefix(capacity))
        pending.removeFirst(windowFrames)
        return result
    }
    mutating func finish() -> [Float]? {
        guard !pending.isEmpty else { return nil }
        defer { pending.removeAll(keepingCapacity: false) }
        return pending
    }
}

struct FinderDiarizationTurn: Equatable {
    let speaker: Int
    let startMs: Int
    var endMs: Int
}

@MainActor
final class FinderTranscriptionQueue: ObservableObject {
    // Keep every WAV/base64 diarization request bounded. Speaker IDs are
    // scoped to each chunk because the model can renumber speakers per call.
    nonisolated private static let diarizationChunkFrames = 5 * 60 * Int(AudioNormalizer.outputSampleRate)
    nonisolated static let diarizationSameSpeakerMergeGapMs = 1_000
    nonisolated static let diarizationMinimumUnknownGapMs = 2_000
    static let maximumQueuedFiles = 16
    static let maximumHistory = 100
    static let windowFrames = 30 * 16_000
    // Text-only replies cannot distinguish repeated speech from duplicated overlap.
    // Keep Finder windows contiguous so repeated lyrics are never removed as duplicates.
    static let overlapFrames = 0

    @Published private(set) var jobs: [FinderJob] = []
    @Published private(set) var submissionError: String?
    @Published private(set) var submissionNeedsAccessHelp = false
    /// Set when the service readiness probe fails; the HUD shows it with a
    /// shortcut to open the Speech Runtime menu.
    @Published private(set) var readinessError: String?
    /// Fixed for one service invocation: the queue is created with the settings
    /// the caller already chose, so the HUD has no toggle of its own.
    let normalizeWithDictionary: Bool
    let cleanupWhitespace: Bool
    let paragraphPauseMs: UInt64
    private let api: RuntimeAPI
    private let ensureRuntimeReady: @MainActor () async throws -> Void
    private let validateModel: (String) throws -> Void
    private var activeID: UUID?
    private var runningTask: Task<Void, Never>?
    /// Readiness is probed once per queue start, not once per file.
    private var runtimeChecked = false
    private var runtimeCheckInFlight = false

    var isRunning: Bool { activeID != nil }
    var queuedCount: Int { jobs.filter { $0.state == .queued || $0.state == .checkingService }.count }

    init(
        api: RuntimeAPI = RuntimeAPI(),
        normalizeWithDictionary: Bool = false,
        cleanupWhitespace: Bool = true,
        paragraphPauseMs: UInt64 = 2_000,
        ensureRuntimeReady: (@MainActor () async throws -> Void)? = nil,
        validateModel: ((String) throws -> Void)? = nil
    ) {
        self.api = api
        self.normalizeWithDictionary = normalizeWithDictionary
        self.cleanupWhitespace = cleanupWhitespace
        self.paragraphPauseMs = paragraphPauseMs
        // Production passes a real probe from AppMain; the no-op default keeps
        // the queue usable in tests without any service dependency.
        self.ensureRuntimeReady = ensureRuntimeReady ?? { }
        self.validateModel = validateModel ?? Self.validateModelInConfiguration
    }

    func enqueue(_ urls: [URL], model: String) throws {
        submissionError = nil
        submissionNeedsAccessHelp = false
        guard !urls.isEmpty else { throw AppFailure(L("finder.error.noFiles")) }
        pruneHistory(forIncoming: urls.count)
        guard urls.count <= Self.maximumQueuedFiles,
              jobs.filter({ $0.state == .queued || $0.state == .checkingService || $0.id == activeID }).count + urls.count <= Self.maximumQueuedFiles else {
            throw AppFailure(L("finder.error.queueFull"))
        }
        guard !model.isEmpty else { throw AppFailure(L("finder.error.noModel")) }
        try validateModel(model)
        var scopedURLs: [(URL, Bool)] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            guard FileManager.default.isReadableFile(atPath: url.path) else {
                scopedURLs.forEach { if $0.1 { $0.0.stopAccessingSecurityScopedResource() } }
                if scoped { url.stopAccessingSecurityScopedResource() }
                throw FinderFileAccessFailure(filename: url.lastPathComponent)
            }
            scopedURLs.append((url, scoped))
        }
        if activeID == nil && !runtimeCheckInFlight &&
            jobs.allSatisfy({ FinderHUDMetrics.finishedStates.contains($0.state) }) {
            for job in jobs where job.scopeActive { job.source.stopAccessingSecurityScopedResource() }
            jobs.removeAll()
        }
        for (url, scoped) in scopedURLs {
            jobs.append(FinderJob(id: UUID(), source: url, model: model, normalizationOptions: nil, scopeActive: scoped))
        }
    }

    /// Starts the queued jobs right away: one service readiness probe per
    /// invocation, then files are processed one by one. There is no manual
    /// start anymore — the service call is the start.
    func start() {
        submissionError = nil
        submissionNeedsAccessHelp = false
        readinessError = nil
        guard queuedCount > 0 else { return }
        // Kick the permission ask off before any processing can race it: a fast
        // first file would otherwise finish before the prompt was even opened.
        Task { await requestNotificationPermission() }
        let options = FinderNormalizationOptions(enabled: normalizeWithDictionary,
                                                 cleanup: normalizeWithDictionary && cleanupWhitespace,
                                                 paragraphPauseMs: paragraphPauseMs)
        for index in jobs.indices where jobs[index].state == .queued && jobs[index].normalizationOptions == nil {
            jobs[index].snapshotNormalizationOptions(options)
        }
        if !runtimeCheckInFlight { runtimeChecked = false }
        runNextIfNeeded()
    }

    func cancel(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        if activeID == id { runningTask?.cancel(); return }
        // A job cancelled while waiting keeps its row with a "Cancelled" status;
        // the in-flight one is marked by finish() once the task observes cancellation.
        jobs[index].state = .cancelled
        jobs[index].detail = L("finder.state.cancelled")
        if jobs[index].scopeActive {
            jobs[index].source.stopAccessingSecurityScopedResource()
            jobs[index].scopeActive = false
        }
    }

    func clearFinished() {
        for job in jobs where FinderHUDMetrics.finishedStates.contains(job.state) && job.scopeActive {
            job.source.stopAccessingSecurityScopedResource()
        }
        jobs.removeAll { FinderHUDMetrics.finishedStates.contains($0.state) }
        if !jobs.contains(where: { $0.readinessFailure }) { readinessError = nil }
    }

    var canRetryReadinessFailure: Bool {
        !runtimeCheckInFlight && jobs.contains { $0.state == .failed && $0.readinessFailure }
    }

    func retryReadinessFailures() {
        guard canRetryReadinessFailure else { return }
        for index in jobs.indices where jobs[index].state == .failed && jobs[index].readinessFailure {
            jobs[index].state = .queued
            jobs[index].readinessFailure = false
            jobs[index].detail = ""
            jobs[index].progress = 0
        }
        start()
    }

    /// "Cancel everything" from the HUD header: the in-flight job, the
    /// readiness probe candidates and every still-queued file.
    func cancelAll() {
        let ids = jobs.filter { FinderHUDMetrics.activeStates.contains($0.state) }.map(\.id)
        for id in ids { cancel(id) }
    }

    func reportSubmissionError(_ error: Error) {
        let message = error.localizedDescription
        submissionError = message
        submissionNeedsAccessHelp = error is FinderFileAccessFailure || (error as? FinderOutputFailure)?.needsAccessHelp == true
    }

    private func pruneHistory(forIncoming count: Int) {
        let finished = jobs.filter { FinderHUDMetrics.finishedStates.contains($0.state) }
        let removeCount = max(0, jobs.count + count - Self.maximumHistory)
        guard removeCount > 0 else { return }
        let ids = Set(finished.prefix(removeCount).map(\.id))
        for job in jobs where ids.contains(job.id) && job.scopeActive { job.source.stopAccessingSecurityScopedResource() }
        jobs.removeAll { ids.contains($0.id) }
    }

    private func runNextIfNeeded() {
        guard activeID == nil, !runtimeCheckInFlight,
              jobs.contains(where: { $0.state == .queued && $0.normalizationOptions != nil }) else { return }
        if !runtimeChecked {
            // One readiness probe per queue start, before the first
            // transcription; every pending file waits in .checkingService.
            runtimeChecked = true
            runtimeCheckInFlight = true
            for index in jobs.indices where jobs[index].state == .queued {
                jobs[index].state = .checkingService
            }
            Task { [weak self] in await self?.completeRuntimeCheck() }
            return
        }
        startNextJob()
    }

    private func completeRuntimeCheck() async {
        do {
            try await ensureRuntimeReady()
            runtimeCheckInFlight = false
            guard jobs.contains(where: { $0.state == .checkingService || $0.state == .queued }) else { return }
            readinessError = nil
            for index in jobs.indices where jobs[index].state == .checkingService {
                jobs[index].state = .queued
            }
            startNextJob()
        } catch {
            runtimeCheckInFlight = false
            guard jobs.contains(where: { $0.state == .checkingService || $0.state == .queued }) else { return }
            failQueuedForReadiness(error)
        }
    }

    private func failQueuedForReadiness(_ error: Error) {
        let detail = Self.mapTransportError(error).localizedDescription
        readinessError = detail
        for index in jobs.indices where jobs[index].state == .queued || jobs[index].state == .checkingService {
            jobs[index].state = .failed
            jobs[index].detail = detail
            jobs[index].readinessFailure = true
        }
        notify(title: L("finder.notification.failed"), body: detail)
    }

    private func startNextJob() {
        guard activeID == nil,
              let index = jobs.firstIndex(where: { $0.state == .queued && $0.normalizationOptions != nil }) else { return }
        let job = jobs[index]
        activeID = job.id
        jobs[index].state = .decoding
        let api = self.api
        let model = job.model
        let modelResident: @Sendable () async -> Bool? = {
            // nil when the daemon cannot be asked: the status is then left alone.
            guard let status = try? await api.health() else { return nil }
            return status.worker?.models?.first { $0.model == model }?.loaded
        }
        runningTask = Task.detached(priority: .utility) { [self] in
            do {
                let rawText = try await Self.process(job: job, api: api, modelResident: modelResident,
                    useDiarization: UserDefaults.standard.bool(forKey: "liveNemotronEnabled")) { amount, phase in
                    await self.update(id: job.id, progress: amount, phase: phase)
                }
                try Task.checkCancellation()
                guard let options = job.normalizationOptions else { throw AppFailure(L("error.response")) }
                let files = try await Self.persistTranscript(rawText: rawText, for: job.source, options: options) { text in
                    await self.update(id: job.id, progress: 0.99, phase: .normalizing)
                    do {
                        let result = try await api.formatText(text, cleanup: options.cleanup,
                            paragraphPauseMs: options.paragraphPauseMs, applyDictionary: true)
                        guard result.rawText == text else { throw AppFailure(L("error.response")) }
                        return FinderNormalizationResponse(result)
                    }
                    catch { throw Self.mapTransportError(error) }
                }
                let fallbackWarning = await self.jobs.first(where: { $0.id == job.id })?.detail ?? ""
                let warnings = files.warnings + (fallbackWarning.isEmpty ? [] : [fallbackWarning])
                let warningDetail = warnings.isEmpty ? "" : warnings.joined(separator: "\n") + "\n"
                let state: FinderJob.State = warnings.isEmpty ? .complete : .completeWithWarning
                await self.finish(id: job.id, state: state, detail: warningDetail + files.outputURL.lastPathComponent)
            } catch is CancellationError {
                await self.finish(id: job.id, state: .cancelled, detail: L("finder.state.cancelled"))
            } catch {
                let detail = error.localizedDescription
                await self.finish(id: job.id, state: .failed, detail: detail,
                                  needsAccessHelp: error is FinderFileAccessFailure || (error as? FinderOutputFailure)?.needsAccessHelp == true)
                await self.notify(title: L("finder.notification.failed"), body: "\(job.source.lastPathComponent): \(error.localizedDescription)")
            }
        }
    }

    private func update(id: UUID, progress: Double, phase: FinderJob.State) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[index].progress = min(max(progress, 0), 1)
        jobs[index].state = phase
    }

    private func finish(id: UUID, state: FinderJob.State, detail: String, needsAccessHelp: Bool = false) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[index].state = state; jobs[index].detail = detail
        jobs[index].needsAccessHelp = needsAccessHelp
        if jobs[index].scopeActive { jobs[index].source.stopAccessingSecurityScopedResource(); jobs[index].scopeActive = false }
        activeID = nil; runningTask = nil
        runNextIfNeeded()
        // One summary notification per drained queue, independent of HUD
        // visibility (hidden or closed panels must still report the outcome).
        // Success is reported only here; failures also notify per file above.
        let summary = FinderHUDMetrics.completionNotification(jobs: jobs)
        if let titleKey = summary.titleKey,
           FinderHUDMetrics.activeStates.isDisjoint(with: Set(jobs.map(\.state))) {
            let body = titleKey == "finder.notification.failed"
                ? String(format: L("finder.notification.summaryFailed"), summary.failed, summary.completed)
                : String(format: L("finder.notification.summaryDone"), summary.completed)
            notify(title: L(titleKey), body: body)
        }
    }

    nonisolated static func persistTranscript(
        rawText: String,
        for source: URL,
        options: FinderNormalizationOptions,
        normalize: @escaping @Sendable (String) async throws -> FinderNormalizationResponse
    ) async throws -> FinderTranscriptFiles {
        guard options.enabled else {
            return FinderTranscriptFiles(outputURL: try writeTranscript(rawText, for: source), warnings: [])
        }
        try Task.checkCancellation()
        let response = try await normalize(rawText)
        try Task.checkCancellation()
        let outputURL = try writeTranscript(response.text, for: source)
        return FinderTranscriptFiles(outputURL: outputURL, warnings: response.warnings)
    }

    private func requestNotificationPermission() async {
        // UNUserNotificationCenter exists only for a bundled app; bare SwiftPM
        // builds and the test runner have none and would crash on lookup.
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
    }

    private func notify(title: String, body: String) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
            let content = UNMutableNotificationContent(); content.title = title; content.body = body
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    /// Transport failures against the local API surface as raw NSURLError texts
    /// ("Could not connect to the server") when the daemon died mid-queue;
    /// present one actionable message instead.
    nonisolated static func mapTransportError(_ error: Error) -> Error {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain,
           [NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost, NSURLErrorTimedOut, NSURLErrorCannotFindHost]
               .contains(nsError.code) {
            return AppFailure(L("finder.error.serviceOff"))
        }
        return error
    }

    private static func validateModelInConfiguration(_ model: String) throws {
        let configured = (try? AppPaths.readConfiguration())?["models"] as? [String: [String: Any]]
        guard let modelPath = configured?[model]?["path"] as? String,
              FileManager.default.fileExists(atPath: modelPath) else {
            throw AppFailure(L("finder.error.modelUnavailable"))
        }
    }

    static func process(job: FinderJob, api: RuntimeAPI,
                        modelResident: (@Sendable () async -> Bool?)? = nil,
                        useDiarization: Bool = false,
                        diarizationFrameLimit: Int = diarizationChunkFrames,
                        progress: @escaping @Sendable (Double, FinderJob.State) async -> Void) async throws -> String {
        var windows = FinderWindowBuffer(windowFrames: windowFrames, overlapFrames: overlapFrames)
        var canonicalSamples: [Float] = []
        var transcript = FinderTranscriptAccumulator()
        let diarizationEnabled = useDiarization
        var normalizer: AudioNormalizer?
        var inputFrames = 0.0
        var firstWindow = true
        guard !diarizationEnabled || diarizationFrameLimit > 0 else {
            throw AppFailure(L("finder.diarization.limit"))
        }
        var diarizationText = ""
        var diarizationChunkNumber = 1
        var diarizedFrames = 0
        // The first request pays the model's cold load (about 30 s on the Neural
        // Engine for GigaAM). Say so instead of showing "transcribing 0%".
        if await modelResident?() == false { await progress(0, .loadingModel) }
        let estimatedFrames: Double = {
            if let file = try? AVAudioFile(forReading: job.source), file.processingFormat.sampleRate > 0 {
                return Double(file.length) * AudioNormalizer.outputSampleRate / file.processingFormat.sampleRate
            }
            if let duration = FinderMediaDecoder.estimatedDurationSeconds(job.source) {
                return duration * AudioNormalizer.outputSampleRate
            }
            return 0
        }()
        try await FinderMediaDecoder.decode(job.source) { input in
            try Task.checkCancellation()
            if normalizer == nil { normalizer = try AudioNormalizer(inputFormat: input.format) }
            inputFrames += Double(input.frameLength) * AudioNormalizer.outputSampleRate / input.format.sampleRate
            let converted = try normalizer!.append(input)
            if diarizationEnabled {
                canonicalSamples.append(contentsOf: converted)
                while canonicalSamples.count >= diarizationFrameLimit {
                    try Task.checkCancellation()
                    let chunk = Array(canonicalSamples.prefix(diarizationFrameLimit))
                    canonicalSamples.removeFirst(diarizationFrameLimit)
                    let fractionBeforeChunk = estimatedFrames > 0
                        ? min(0.95, Double(diarizedFrames) / estimatedFrames * 0.95)
                        : 0
                    await progress(fractionBeforeChunk, .diarizing)
                    diarizationText += try await Self.transcribeDiarizationChunk(
                        chunk, number: diarizationChunkNumber, startFrame: diarizedFrames,
                        job: job, api: api,
                        onASRStarted: { await progress(fractionBeforeChunk, .transcribing) }
                    )
                    diarizationChunkNumber += 1
                    diarizedFrames += chunk.count
                    let fraction = estimatedFrames > 0
                        ? min(0.95, Double(diarizedFrames) / estimatedFrames * 0.95)
                        : 0.5
                    await progress(fraction, .transcribing)
                }
            } else {
                windows.append(converted)
                while let samples = windows.takeReady() {
                    try Task.checkCancellation()
                    transcript.append(try await api.transcribeBatch(samples: samples, model: job.model))
                    if firstWindow { firstWindow = false; await progress(0, .transcribing) }
                }
            }
            // Unknown duration must not use a fictitious ten-minute denominator:
            // that made hour-long MKV files jump to 90% in seconds.
            if !diarizationEnabled {
                let fraction = estimatedFrames > 0 ? min(0.95, inputFrames / estimatedFrames * 0.95) : 0
                await progress(fraction, .transcribing)
            }
        }
        try Task.checkCancellation()
        guard let normalizer else { throw AppFailure(L("finder.error.empty")) }
        try Task.checkCancellation()
        let finalSamples = try normalizer.finish()
        if !diarizationEnabled {
            windows.append(finalSamples)
            if let samples = windows.finish() {
                transcript.append(try await api.transcribeBatch(samples: samples, model: job.model))
            }
            let ordinary = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !ordinary.isEmpty else { throw AppFailure(L("finder.error.emptyResult")) }
            return ordinary + "\n"
        }
        canonicalSamples.append(contentsOf: finalSamples)
        if !canonicalSamples.isEmpty {
            let fractionBeforeChunk = estimatedFrames > 0
                ? min(0.95, Double(diarizedFrames) / estimatedFrames * 0.95)
                : 0
            await progress(fractionBeforeChunk, .diarizing)
            diarizationText += try await Self.transcribeDiarizationChunk(
                canonicalSamples, number: diarizationChunkNumber, startFrame: diarizedFrames,
                job: job, api: api,
                onASRStarted: { await progress(fractionBeforeChunk, .transcribing) }
            )
            diarizedFrames += canonicalSamples.count
        }
        let ordinary = diarizationText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ordinary.isEmpty else { throw AppFailure(L("finder.error.emptyResult")) }
        await progress(0.99, .transcribing)
        return ordinary + "\n"
    }

    private static func transcribeDiarizationChunk(
        _ chunk: [Float], number: Int, startFrame: Int, job: FinderJob, api: RuntimeAPI,
        onASRStarted: @escaping @Sendable () async -> Void
    ) async throws -> String {
        try Task.checkCancellation()
        let durationMs = Int(Double(chunk.count) / AudioNormalizer.outputSampleRate * 1_000)
        let responseTurns = try await api.diarizationTurns(wav: Self.diarizationWAV(chunk), durationMs: durationMs)
        let turns = Self.mergeDiarizationTurns(responseTurns.map {
            FinderDiarizationTurn(speaker: $0.speaker, startMs: $0.startMs, endMs: $0.endMs)
        })
        await onASRStarted()
        let startLabel = Self.formatTime(milliseconds: Int(Double(startFrame) / AudioNormalizer.outputSampleRate * 1_000))
        let endLabel = Self.formatTime(milliseconds: Int(Double(startFrame + chunk.count) / AudioNormalizer.outputSampleRate * 1_000))
        var text = String(format: L("finder.diarization.chunk"), number, startLabel, endLabel) + "\n\n"
        guard !turns.isEmpty else {
            let recognized = try await transcribeRange(chunk, 0..<chunk.count, job: job, api: api)
            if !recognized.isEmpty {
                text += String(format: L("finder.diarization.unknownSpeaker"), recognized) + "\n\n"
            }
            return text
        }
        var cursor = 0
        for turn in turns {
            try Task.checkCancellation()
            let start = max(cursor, min(chunk.count, turn.startMs * 16))
            let end = min(chunk.count, turn.endMs * 16)
            guard end > start else { continue }
            if start > cursor {
                let gapFrames = start - cursor
                if Self.shouldTranscribeUnknownGap(frames: gapFrames) {
                    let gapText = try await transcribeRange(chunk, cursor..<start, job: job, api: api)
                    if !gapText.isEmpty { text += String(format: L("finder.diarization.unknownSpeaker"), gapText) + "\n\n" }
                }
            }
            let recognized = try await transcribeRange(chunk, start..<end, job: job, api: api)
            if !recognized.isEmpty {
                text += String(format: L("finder.diarization.speaker"), turn.speaker, recognized) + "\n\n"
            }
            cursor = max(cursor, end)
        }
        if cursor < chunk.count {
            let gapFrames = chunk.count - cursor
            if Self.shouldTranscribeUnknownGap(frames: gapFrames) {
                let tail = try await transcribeRange(chunk, cursor..<chunk.count, job: job, api: api)
                if !tail.isEmpty { text += String(format: L("finder.diarization.unknownSpeaker"), tail) + "\n\n" }
            }
        }
        return text
    }

    nonisolated static func mergeDiarizationTurns(
        _ turns: [FinderDiarizationTurn], maximumGapMs: Int = diarizationSameSpeakerMergeGapMs
    ) -> [FinderDiarizationTurn] {
        var merged: [FinderDiarizationTurn] = []
        for turn in turns.sorted(by: { $0.startMs < $1.startMs }) where turn.endMs > turn.startMs {
            if let lastIndex = merged.indices.last,
               merged[lastIndex].speaker == turn.speaker,
               turn.startMs - merged[lastIndex].endMs <= maximumGapMs {
                merged[lastIndex].endMs = max(merged[lastIndex].endMs, turn.endMs)
            } else {
                merged.append(turn)
            }
        }
        return merged
    }

    nonisolated static func shouldTranscribeUnknownGap(frames: Int) -> Bool {
        frames >= diarizationMinimumUnknownGapMs * 16
    }

    private static func transcribeRange(_ audio: [Float], _ range: Range<Int>, job: FinderJob, api: RuntimeAPI) async throws -> String {
        let maximum = 30 * Int(AudioNormalizer.outputSampleRate)
        var text = ""
        var start = range.lowerBound
        while start < range.upperBound {
            try Task.checkCancellation()
            let end = min(range.upperBound, start + maximum)
            let part = try await api.transcribeBatch(samples: Array(audio[start..<end]), model: job.model)
            text += part + " "
            start = end
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func formatTime(milliseconds: Int) -> String {
        let totalSeconds = max(0, milliseconds / 1_000)
        return String(format: "%02d:%02d:%02d", totalSeconds / 3_600,
                      (totalSeconds / 60) % 60, totalSeconds % 60)
    }

    private static func diarizationWAV(_ samples: [Float]) -> Data {
        var data = Data(capacity: 44 + samples.count * 2)
        data.append(contentsOf: "RIFF".utf8); data.appendLE(UInt32(samples.count * 2 + 36))
        data.append(contentsOf: "WAVEfmt ".utf8); data.appendLE(UInt32(16))
        data.appendLE(UInt16(1)); data.appendLE(UInt16(1)); data.appendLE(UInt32(16_000))
        data.appendLE(UInt32(32_000)); data.appendLE(UInt16(2)); data.appendLE(UInt16(16))
        data.append(contentsOf: "data".utf8); data.appendLE(UInt32(samples.count * 2))
        for sample in samples {
            let clipped = max(-1, min(1, sample.isFinite ? sample : 0))
            data.appendLE(Int16((clipped * (clipped < 0 ? 32768 : 32767)).rounded()))
        }
        return data
    }

    nonisolated static func writeTranscript(_ text: String, for source: URL) throws -> URL {
        let temporary = source.deletingLastPathComponent().appendingPathComponent(".speech-runtime-\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw outputFailure(source: source, code: errno) }
        var keepTemporary = true
        defer { _ = close(descriptor); if keepTemporary { _ = unlink(temporary.path) } }
        let data = Data(text.utf8)
        try data.withUnsafeBytes { bytes in
            var cursor = 0
            while cursor < bytes.count {
                let written = write(descriptor, bytes.baseAddress!.advanced(by: cursor), bytes.count - cursor)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw outputFailure(source: source, code: errno)
                }
                guard written > 0 else { throw AppFailure(String(format: L("finder.error.output"), source.lastPathComponent, "write returned zero bytes")) }
                cursor += written
            }
        }
        guard fsync(descriptor) == 0 else { throw outputFailure(source: source, code: errno) }
        try Task.checkCancellation()
        var index = 0
        while true {
            let stem = source.deletingPathExtension().lastPathComponent
            let suffix = index == 0 ? "" : " \(index)"
            let name = "\(stem)\(suffix).txt"
            let destination = source.deletingLastPathComponent().appendingPathComponent(name)
            if renameatx_np(AT_FDCWD, temporary.path, AT_FDCWD, destination.path, UInt32(RENAME_EXCL)) == 0 {
                keepTemporary = false
                return destination
            }
            guard errno == EEXIST else { throw outputFailure(source: source, code: errno) }
            index += 1
        }
    }

    private nonisolated static func outputFailure(source: URL, code: Int32) -> FinderOutputFailure {
        FinderOutputFailure(message: String(format: L("finder.error.output"), source.lastPathComponent, String(cString: strerror(code))),
                            systemErrorCode: code)
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var littleEndian = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndian) { append(contentsOf: $0) }
    }
}

struct FinderTranscriptFiles: Sendable {
    let outputURL: URL
    let warnings: [String]
}

@MainActor
final class FinderServiceProvider: NSObject {
    let queue: FinderTranscriptionQueue
    private let model: () -> String?
    init(queue: FinderTranscriptionQueue, model: @escaping () -> String?) { self.queue = queue; self.model = model }

    @objc func transcribeFiles(_ pasteboard: NSPasteboard, userData: String?, error errorPointer: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        do {
            guard let model = model() else { throw AppFailure(L("finder.error.noModel")) }
            try queue.enqueue(urls, model: model)
            queue.start()
            FinderQueueWindowController.shared.show(queue: queue)
        } catch {
            queue.reportSubmissionError(error)
            FinderQueueWindowController.shared.show(queue: queue)
            errorPointer.pointee = error.localizedDescription as NSString
        }
    }
}
#endif
