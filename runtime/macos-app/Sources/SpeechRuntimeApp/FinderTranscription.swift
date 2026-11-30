#if os(macOS)
import AppKit
import AVFoundation
import Combine
import Darwin
import Foundation
import SpeechRuntimeCore
import UserNotifications

struct FinderJob: Identifiable {
    enum State: Equatable { case queued, decoding, transcribing, complete, failed, cancelled }
    let id: UUID
    let source: URL
    let model: String
    var progress: Double = 0
    var state: State = .queued
    var detail: String = ""
    var needsAccessHelp = false
    var scopeActive = false
}

struct FinderFileAccessFailure: LocalizedError {
    let filename: String
    var errorDescription: String? { String(format: L("finder.error.access"), filename) }
}

/// Keeps only the overlap comparison window in memory; full transcript chunks are
/// joined once at the end instead of reparsing the whole transcript per media window.
struct FinderTranscriptAccumulator {
    private var chunks: [String] = []
    private var suffix: [(text: String, normalized: String)] = []
    private let suffixLimit = 24

    mutating func append(_ next: String) {
        let words = next.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return }
        let limit = min(suffix.count, words.count, suffixLimit)
        var overlap = 0
        if limit > 0 {
            for count in stride(from: limit, through: 1, by: -1) {
                if suffix.suffix(count).map(\.normalized) == words.prefix(count).map(Self.normalized) {
                    overlap = count
                    break
                }
            }
        }
        let tail = Array(words.dropFirst(overlap))
        if !tail.isEmpty { chunks.append(tail.joined(separator: " ")) }
        for word in words {
            suffix.append((word, Self.normalized(word)))
            if suffix.count > suffixLimit { suffix.removeFirst(suffix.count - suffixLimit) }
        }
    }

    var text: String { chunks.joined(separator: " ") }

    private static func normalized(_ word: String) -> String {
        word.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
    }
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

@MainActor
final class FinderTranscriptionQueue: ObservableObject {
    static let maximumQueuedFiles = 16
    static let maximumHistory = 100
    static let windowFrames = 30 * 16_000
    static let overlapFrames = 2 * 16_000

    @Published private(set) var jobs: [FinderJob] = []
    @Published private(set) var submissionError: String?
    @Published private(set) var submissionNeedsAccessHelp = false
    private let api: RuntimeAPI
    private var activeID: UUID?
    private var runningTask: Task<Void, Never>?

    init(api: RuntimeAPI = RuntimeAPI()) { self.api = api }

    func enqueue(_ urls: [URL], model: String) throws {
        submissionError = nil
        submissionNeedsAccessHelp = false
        guard !urls.isEmpty else { throw AppFailure(L("finder.error.noFiles")) }
        pruneHistory(forIncoming: urls.count)
        guard urls.count <= Self.maximumQueuedFiles,
              jobs.filter({ $0.state == .queued || $0.id == activeID }).count + urls.count <= Self.maximumQueuedFiles else {
            throw AppFailure(L("finder.error.queueFull"))
        }
        guard !model.isEmpty else { throw AppFailure(L("finder.error.noModel")) }
        let configured = (try? AppPaths.readConfiguration())?["models"] as? [String: [String: Any]]
        guard let modelPath = configured?[model]?["path"] as? String,
              FileManager.default.fileExists(atPath: modelPath) else {
            throw AppFailure(L("finder.error.modelUnavailable"))
        }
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
        for (url, scoped) in scopedURLs { jobs.append(FinderJob(id: UUID(), source: url, model: model, scopeActive: scoped)) }
        Task { await requestNotificationPermission() }
        runNextIfNeeded()
    }

    func cancel(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        if activeID == id { runningTask?.cancel(); return }
        var job = jobs.remove(at: index)
        job.state = .cancelled
        if job.scopeActive { job.source.stopAccessingSecurityScopedResource() }
    }

    func clearFinished() { jobs.removeAll { $0.state == .complete || $0.state == .failed || $0.state == .cancelled } }

    func reportSubmissionError(_ error: Error) {
        let message = error.localizedDescription
        submissionError = message
        submissionNeedsAccessHelp = error is FinderFileAccessFailure
    }

    private func pruneHistory(forIncoming count: Int) {
        let finished = jobs.filter { $0.state == .complete || $0.state == .failed || $0.state == .cancelled }
        let removeCount = max(0, jobs.count + count - Self.maximumHistory)
        guard removeCount > 0 else { return }
        let ids = Set(finished.prefix(removeCount).map(\.id))
        jobs.removeAll { ids.contains($0.id) }
    }

    private func runNextIfNeeded() {
        guard activeID == nil, let index = jobs.firstIndex(where: { $0.state == .queued }) else { return }
        let job = jobs[index]
        activeID = job.id
        jobs[index].state = .decoding
        let api = self.api
        runningTask = Task.detached(priority: .utility) { [self] in
            do {
                let text = try await Self.process(job: job, api: api) { amount, phase in
                    await self.update(id: job.id, progress: amount, phase: phase)
                }
                try Task.checkCancellation()
                let output = try Self.writeTranscript(text, for: job.source)
                await self.finish(id: job.id, state: .complete, detail: output.lastPathComponent)
                await self.notify(title: L("finder.notification.done"), body: job.source.lastPathComponent)
            } catch is CancellationError {
                await self.finish(id: job.id, state: .cancelled, detail: L("finder.state.cancelled"))
            } catch {
                let detail = error.localizedDescription
                await self.finish(id: job.id, state: .failed, detail: detail,
                                  needsAccessHelp: error is FinderFileAccessFailure)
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
    }

    private func requestNotificationPermission() async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
    }

    private func notify(title: String, body: String) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
            let content = UNMutableNotificationContent(); content.title = title; content.body = body
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    private static func process(job: FinderJob, api: RuntimeAPI,
                                progress: @escaping @Sendable (Double, FinderJob.State) async -> Void) async throws -> String {
        var windows = FinderWindowBuffer(windowFrames: windowFrames, overlapFrames: overlapFrames)
        var transcript = FinderTranscriptAccumulator()
        var normalizer: AudioNormalizer?
        var inputFrames = 0.0
        let estimatedFrames: Double = {
            if let file = try? AVAudioFile(forReading: job.source), file.processingFormat.sampleRate > 0 {
                return Double(file.length) * AudioNormalizer.outputSampleRate / file.processingFormat.sampleRate
            }
            return 0
        }()
        try await FinderMediaDecoder.decode(job.source) { input in
            try Task.checkCancellation()
            if normalizer == nil { normalizer = try AudioNormalizer(inputFormat: input.format) }
            inputFrames += Double(input.frameLength) * AudioNormalizer.outputSampleRate / input.format.sampleRate
            windows.append(try normalizer!.append(input))
            while let samples = windows.takeReady() {
                try Task.checkCancellation()
                let recognized = try await api.transcribeBatch(samples: samples, model: job.model)
                transcript.append(recognized)
            }
            let fraction = estimatedFrames > 0 ? min(0.9, inputFrames / estimatedFrames * 0.9) : min(0.9, inputFrames / (10 * 60 * AudioNormalizer.outputSampleRate) * 0.9)
            await progress(fraction, .transcribing)
        }
        guard let normalizer else { throw AppFailure(L("finder.error.empty")) }
        windows.append(try normalizer.finish())
        if let samples = windows.finish() {
            let recognized = try await api.transcribeBatch(samples: samples, model: job.model)
            transcript.append(recognized)
        }
        await progress(0.99, .transcribing)
        let text = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw AppFailure(L("finder.error.emptyResult")) }
        return text + "\n"
    }

    nonisolated static func writeTranscript(_ text: String, for source: URL) throws -> URL {
        let destination = source.deletingLastPathComponent()
            .appendingPathComponent(source.deletingPathExtension().lastPathComponent + " Transcribed.txt")
        let temporary = source.deletingLastPathComponent().appendingPathComponent(".speech-runtime-\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw AppFailure(String(format: L("finder.error.output"), source.lastPathComponent, String(cString: strerror(errno)))) }
        var keepTemporary = true
        defer { _ = close(descriptor); if keepTemporary { _ = unlink(temporary.path) } }
        let data = Data(text.utf8)
        try data.withUnsafeBytes { bytes in
            var cursor = 0
            while cursor < bytes.count {
                let written = write(descriptor, bytes.baseAddress!.advanced(by: cursor), bytes.count - cursor)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw AppFailure(String(format: L("finder.error.output"), source.lastPathComponent, String(cString: strerror(errno))))
                }
                guard written > 0 else { throw AppFailure(String(format: L("finder.error.output"), source.lastPathComponent, "write returned zero bytes")) }
                cursor += written
            }
        }
        guard fsync(descriptor) == 0 else { throw AppFailure(String(format: L("finder.error.output"), source.lastPathComponent, String(cString: strerror(errno)))) }
        try Task.checkCancellation()
        guard renameatx_np(AT_FDCWD, temporary.path, AT_FDCWD, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw AppFailure(String(format: L("finder.error.collision"), destination.lastPathComponent)) }
            throw AppFailure(String(format: L("finder.error.output"), source.lastPathComponent, String(cString: strerror(errno))))
        }
        keepTemporary = false
        return destination
    }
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
            FinderQueueWindowController.shared.show(queue: queue)
        } catch {
            queue.reportSubmissionError(error)
            FinderQueueWindowController.shared.show(queue: queue)
            errorPointer.pointee = error.localizedDescription as NSString
        }
    }
}
#endif
