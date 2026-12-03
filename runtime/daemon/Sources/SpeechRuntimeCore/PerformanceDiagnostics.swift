import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// A fixed vocabulary: no request IDs, model paths, tokens, text or audio enter diagnostics.
public enum PerformanceStage: String, Codable, CaseIterable, Sendable {
    case batchRequest, streamOpen, streamPush, streamFinish
    case audioConversion, vadEndpoint, batchInference, streamInference, batchQueue, streamQueue
    case modelLoad, turnInference, turnRequest, diarization, ttsLoad, ttsSynthesis
    case textPostprocess, textNormalize, textFormat

    static func route(method: String, path: String) -> Self? {
        guard method == "POST" else { return nil }
        switch path {
        case "/v1/audio/transcriptions": return .batchRequest
        case "/v1/streams": return .streamOpen
        case "/v1/streams/audio": return .streamPush
        case "/v1/streams/end": return .streamFinish
        case "/v1/audio/turn": return .turnRequest
        case "/v1/audio/diarization": return .diarization
        case "/v1/tts/models/load": return .ttsLoad
        case "/v1/tts/synthesize": return .ttsSynthesis
        case "/v1/text/postprocess": return .textPostprocess
        case "/v1/text/normalize": return .textNormalize
        default: return nil // No health checks, long polls or management traffic.
        }
    }
}

public struct PerformanceControl: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var generation: UUID
    public var historyGeneration: UUID

    static let initial = Self(enabled: false,
        generation: UUID(uuidString: "00000000-0000-0000-0000-000000000000")!,
        historyGeneration: UUID(uuidString: "00000000-0000-0000-0000-000000000000")!)
}

public struct PerformanceMetric: Codable, Equatable, Sendable, Identifiable {
    public var id: PerformanceStage { stage }
    public let stage: PerformanceStage
    public let count: Int
    public let averageMs: Double
    public let lastMs: Double
    public let minimumMs: Double
    public let maximumMs: Double
    public let failures: Int
}

public struct PerformanceSnapshot: Codable, Equatable, Sendable {
    public let generation: UUID
    public let daemonPID: Int32
    public let updatedAt: Date
    public let metrics: [PerformanceMetric]
}

struct PerformanceHistoryRecord: Codable, Sendable {
    let historyGeneration: UUID
    let from: Date
    let to: Date
    let daemonPID: Int32
    let metrics: [PerformanceMetric]
}

/// Shared by the GUI and daemon, but never exposed over HTTP. The daemon is the
/// only measurement writer. A cross-process lock serializes publication, toggles
/// and Clear; generation checks prevent a delayed writer from restoring old data.
public struct PerformanceStore: Sendable {
    public static let historyLimitBytes = 1_048_576
    public static let retentionDays = 7
    public static let rollingLimit = 100
    public let directory: URL
    private var fm: FileManager { .default }
    private var controlURL: URL { directory.appendingPathComponent("control.json") }
    private var snapshotURL: URL { directory.appendingPathComponent("snapshot.json") }
    private var historyURL: URL { directory.appendingPathComponent("history.jsonl") }

    public init(directory: URL) { self.directory = directory }

    public func prepareDirectory() throws {
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
    }

    public func control() -> PerformanceControl {
        guard let data = try? readBounded(controlURL, limit: 4096),
              let value = try? JSONDecoder().decode(PerformanceControl.self, from: data) else {
            return .initial
        }
        return value
    }

    public func snapshot(for control: PerformanceControl, daemonPID: Int32) -> PerformanceSnapshot? {
        guard control.enabled, let data = try? readBounded(snapshotURL, limit: 65_536),
              let snapshot = try? JSONDecoder().decode(PerformanceSnapshot.self, from: data),
              snapshot.generation == control.generation, snapshot.daemonPID == daemonPID else { return nil }
        return snapshot
    }

    public var historyBytes: Int64 {
        (try? fm.attributesOfItem(atPath: historyURL.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    @discardableResult
    public func setEnabled(_ enabled: Bool) throws -> PerformanceControl {
        try withLock {
            var value = control()
            guard value.enabled != enabled else { return value }
            value.enabled = enabled
            value.generation = UUID()
            try write(JSONEncoder().encode(value), to: controlURL)
            return value
        }
    }

    @discardableResult
    public func clear() throws -> PerformanceControl {
        try withLock {
            var value = control()
            value.generation = UUID()
            value.historyGeneration = UUID()
            // Invalidate all in-flight spans and snapshots before deleting files.
            try write(JSONEncoder().encode(value), to: controlURL)
            for url in [historyURL, snapshotURL] where fm.fileExists(atPath: url.path) {
                try fm.removeItem(at: url)
            }
            return value
        }
    }

    fileprivate func publish(_ snapshot: PerformanceSnapshot?, record: PerformanceHistoryRecord?,
                             expected: PerformanceControl) throws {
        guard snapshot != nil || record != nil else { return }
        try withLock {
            let current = control()
            // A disabled or reset generation may never publish a stale snapshot.
            if let snapshot, current == expected, current.enabled {
                try write(JSONEncoder().encode(snapshot), to: snapshotURL)
            }
            // On disabling, flush the last partial minute; on Clear, discard it.
            if let record, current.historyGeneration == record.historyGeneration {
                try append(record)
            }
        }
    }

    private func append(_ record: PerformanceHistoryRecord) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let cutoff = record.to.addingTimeInterval(-Double(Self.retentionDays) * 86_400)
        // Bounded reads even if a stale or externally edited file is oversized.
        let old = (try? readBounded(historyURL, limit: Self.historyLimitBytes)) ?? Data()
        var lines = old.split(separator: 10).filter { line in
            guard let entry = try? decoder.decode(PerformanceHistoryRecord.self, from: Data(line)) else { return false }
            return entry.historyGeneration == record.historyGeneration && entry.to >= cutoff
        }.map { Data($0) }
        let line = try encoder.encode(record)
        guard line.count + 1 <= Self.historyLimitBytes else { return }
        lines.append(line)
        var bytes = lines.reduce(0) { $0 + $1.count + 1 }
        var first = 0
        while bytes > Self.historyLimitBytes, first < lines.count {
            bytes -= lines[first].count + 1
            first += 1
        }
        var output = Data(capacity: bytes)
        for entry in lines.dropFirst(first) { output.append(entry); output.append(10) }
        try write(output, to: historyURL)
    }

    private func readBounded(_ url: URL, limit: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw CocoaError(.fileReadTooLarge) }
        return data
    }

    private func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func withLock<T>(_ body: () throws -> T) throws -> T {
        try prepareDirectory()
        let lockURL = directory.appendingPathComponent(".lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { _ = close(fd) }
        // Do not block a UI action or daemon indefinitely if another process stalls.
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }
}

private struct PerformanceWindow {
    private var samples = [Double](repeating: 0, count: PerformanceStore.rollingLimit)
    private var errors = [Bool](repeating: false, count: PerformanceStore.rollingLimit)
    private var next = 0
    private var count = 0
    private var sum = 0.0
    private var failures = 0
    private var last = 0.0

    mutating func add(_ ms: Double, failed: Bool) {
        if count == samples.count {
            sum -= samples[next]
            if errors[next] { failures -= 1 }
        } else { count += 1 }
        samples[next] = ms; errors[next] = failed
        sum += ms; last = ms
        if failed { failures += 1 }
        next = (next + 1) % samples.count
    }

    func metric(_ stage: PerformanceStage) -> PerformanceMetric {
        let used = samples.prefix(count)
        return PerformanceMetric(stage: stage, count: count, averageMs: max(0, sum / Double(count)),
            lastMs: last, minimumMs: used.min() ?? 0, maximumMs: used.max() ?? 0, failures: failures)
    }
}

private struct PerformanceAggregate {
    var count = 0
    var sum = 0.0
    var min = Double.infinity
    var max = 0.0
    var last = 0.0
    var failures = 0

    mutating func add(_ ms: Double, failed: Bool) {
        count += 1; sum += ms; last = ms
        min = Swift.min(min, ms); max = Swift.max(max, ms)
        if failed { failures += 1 }
    }

    func metric(_ stage: PerformanceStage) -> PerformanceMetric {
        PerformanceMetric(stage: stage, count: count, averageMs: sum / Double(count),
            lastMs: last, minimumMs: min, maximumMs: max, failures: failures)
    }
}

/// Fast path: fixed-size state and monotonic timing only. All disk I/O is on the
/// daemon's two-second maintenance task, outside the hot-path lock.
public final class PerformanceProfiler: @unchecked Sendable {
    struct Ticket: Sendable {
        let generation: UUID
        let started: UInt64
    }

    private let store: PerformanceStore
    private let lock = NSLock()
    private var control: PerformanceControl
    private var windows: [PerformanceStage: PerformanceWindow] = [:]
    private var aggregates: [PerformanceStage: PerformanceAggregate] = [:]
    private var dirty = false
    private var bucketFrom = Date()
    private var bucketClock = DispatchTime.now().uptimeNanoseconds
    private let pid = ProcessInfo.processInfo.processIdentifier
    // Only the maintenance task mutates this; retry a failed write once per tick,
    // with fixed-size aggregated state and no per-operation I/O or log messages.
    private var pendingRecord: PerformanceHistoryRecord?
    private var pendingSnapshot: PerformanceSnapshot?

    public init(store: PerformanceStore) {
        self.store = store
        self.control = store.control()
    }

    func begin() -> Ticket? {
        lock.lock(); defer { lock.unlock() }
        guard control.enabled else { return nil }
        return Ticket(generation: control.generation, started: DispatchTime.now().uptimeNanoseconds)
    }

    func finish(_ ticket: Ticket?, stage: PerformanceStage, succeeded: Bool = true) {
        guard let ticket else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        record(ticket, stage: stage, milliseconds: Double(now - ticket.started) / 1_000_000,
               failed: !succeeded)
    }

    func record(_ ticket: Ticket?, stage: PerformanceStage, milliseconds: Double, failed: Bool = false) {
        guard let ticket, milliseconds.isFinite, milliseconds >= 0 else { return }
        lock.lock(); defer { lock.unlock() }
        guard control.enabled, ticket.generation == control.generation else { return }
        windows[stage, default: PerformanceWindow()].add(milliseconds, failed: failed)
        aggregates[stage, default: PerformanceAggregate()].add(milliseconds, failed: failed)
        dirty = true
    }

    // Retain only selected numeric fields already emitted by the worker.
    func recordWorkerReply(_ ticket: Ticket?, op: String, result: [String: Any]) {
        guard let ticket else { return }
        func metric(_ key: String, _ stage: PerformanceStage) {
            if let value = result[key] as? NSNumber {
                record(ticket, stage: stage, milliseconds: value.doubleValue)
            }
        }
        switch op {
        case "transcribe": metric("asr_ms", .batchInference); metric("queue_ms", .batchQueue)
        case "load": metric("load_ms", .modelLoad)
        case "turn": metric("inference_ms", .turnInference)
        case "session_audio": metric("vad_endpoint_ms", .vadEndpoint)
        case "stream_final": metric("asr_ms", .streamInference); metric("queue_ms", .streamQueue)
        default: break
        }
    }

    /// Call serially from one maintenance task, and once after that task stops.
    /// A generation change drops pending data after Clear, and a normal disable
    /// flushes at most the last partial minute. Idle periods write nothing.
    public func tick(force: Bool = false) {
        let desired = store.control()
        let now = Date()
        let uptime = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        let changed = desired != control
        if changed || force || (uptime - bucketClock >= 60_000_000_000 && !aggregates.isEmpty) {
            if !aggregates.isEmpty, desired.historyGeneration == control.historyGeneration {
                let metrics = PerformanceStage.allCases.compactMap { stage in aggregates[stage]?.metric(stage) }
                pendingRecord = PerformanceHistoryRecord(historyGeneration: control.historyGeneration,
                    from: bucketFrom, to: now, daemonPID: pid, metrics: metrics)
            }
            aggregates.removeAll(keepingCapacity: true)
            bucketFrom = now; bucketClock = uptime
        } else if aggregates.isEmpty {
            bucketFrom = now; bucketClock = uptime
        }
        if changed {
            if desired.historyGeneration != control.historyGeneration { pendingRecord = nil }
            windows.removeAll(keepingCapacity: true)
            pendingSnapshot = nil
            control = desired
            dirty = false
        }
        if control.enabled, dirty {
            pendingSnapshot = PerformanceSnapshot(generation: control.generation, daemonPID: pid, updatedAt: now,
                metrics: PerformanceStage.allCases.compactMap { stage in windows[stage]?.metric(stage) })
            dirty = false
        }
        let snapshot = pendingSnapshot
        let history = pendingRecord
        lock.unlock()
        // Fail closed on I/O errors; no raw payload and no unbounded retry queue.
        do {
            try store.publish(snapshot, record: history, expected: desired)
            pendingSnapshot = nil; pendingRecord = nil
        } catch { /* Retry on next tick; a newer minute can replace a failed one. */ }
    }
}
