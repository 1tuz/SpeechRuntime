import AVFoundation
import Foundation

/// Maintenance drain window backed by one absolute deadline. While a window is
/// armed and unexpired, routes that create new work answer 503 and everything
/// else stays available. The deadline clears itself on expiry, so a stale flag
/// can never block work forever. Pure bookkeeping, so it is unit-tested directly.
actor DrainGate {
    /// Applied when a drain is armed without an explicit `ttl_seconds`.
    static let defaultTTLSeconds = 120
    /// Every requested window is clamped into this range, seconds.
    static let ttlRange = 1...600
    /// `Retry-After` header value sent with drain rejections, seconds.
    static let retryAfter = "30"

    private var deadline: ContinuousClock.Instant?

    /// True only while `now` is before the armed deadline. Expiry clears the
    /// window as a side effect, like `SessionTable.sweep` reaping entries.
    func isDraining(now: ContinuousClock.Instant = .now) -> Bool {
        guard let armed = deadline else { return false }
        guard now < armed else {
            deadline = nil
            return false
        }
        return true
    }

    /// Arms (or clears) the window and returns the effective draining state.
    /// The deadline is recomputed from `now`, so arming a live window extends
    /// it rather than accumulating; `ttl_seconds` is clamped into `ttlRange`.
    func set(_ draining: Bool, ttlSeconds: Double?, now: ContinuousClock.Instant = .now) -> Bool {
        guard draining else {
            deadline = nil
            return false
        }
        let requested = ttlSeconds ?? Double(Self.defaultTTLSeconds)
        let clamped = min(max(requested, Double(Self.ttlRange.lowerBound)), Double(Self.ttlRange.upperBound))
        deadline = now.advanced(by: .seconds(Int(clamped)))
        return true
    }
}

actor SessionTable {
    private enum AudioWaiterResult {
        case acquired
        case cancelled
    }

    private struct AudioWaiter {
        var id: UUID
        var continuation: CheckedContinuation<AudioWaiterResult, Never>
    }

    private struct Entry {
        var model: String
        var samples: Int
        var ended: Bool
        var endedAt: Date?
        /// Worker generation the session was opened against; mismatch means the worker died.
        var generation: Int
        /// Last audio push or event poll; an open stream silent for the whole
        /// `abandonedTTL` is treated as left behind by a dead client.
        var lastActivity: Date
        /// Converter state belongs to this stream only and is released when it ends.
        var audioNormalizer: AudioNormalizer?
        var audioBusy: Bool
        var audioWaiters: [AudioWaiter]
        var sequenceMode: Bool? = nil
        var lastSequence: Int? = nil
        var lastDigest: Data? = nil
    }

    /// Ended/cancelled sessions live this much longer so late event polls can still read them.
    static let endedGrace: TimeInterval = 300
    /// A stream with neither audio nor polls for this long is abandoned: the worker
    /// session is cancelled and its unprocessed audio is discarded.
    static let abandonedTTL: TimeInterval = 900
    static let maxQueuedAudioRequests = 8
    static let maxOpenSessions = 16
    static let maxEntries = 512

    private var entries: [String: Entry] = [:]
    private var openingSessions = 0

    func reserveOpen() throws {
        guard entries.count + openingSessions < Self.maxEntries else {
            throw ResourceLimitError("stream retention limit reached; retry after ended streams expire")
        }
        guard entries.values.filter({ !$0.ended }).count + openingSessions < Self.maxOpenSessions else {
            throw ResourceLimitError("stream limit reached; close an active stream and retry")
        }
        openingSessions += 1
    }

    func openingCount() -> Int { openingSessions }

    func releaseOpen() {
        openingSessions = max(0, openingSessions - 1)
    }

    func insert(_ id: String, model: String, config: [String: Any], generation: Int) {
        entries[id] = Entry(model: model, samples: 0, ended: false, endedAt: nil, generation: generation,
                            lastActivity: Date(), audioNormalizer: nil, audioBusy: false, audioWaiters: [])
    }

    /// Called only while the audio lane is held. Duplicate the most recent acknowledged
    /// chunk only if its bytes and audio format match exactly.
    func checkSequence(_ id: String, sequence: Int?, digest: Data) throws -> Int? {
        guard var entry = entries[id], !entry.ended else { throw RuntimeError.message("stream is not active") }
        if let mode = entry.sequenceMode, mode != (sequence != nil) {
            throw RuntimeError.message("cannot mix sequenced and unsequenced audio")
        }
        entry.sequenceMode = sequence != nil
        entries[id] = entry
        guard let sequence else { return nil }
        if let last = entry.lastSequence, sequence == last {
            guard entry.lastDigest == digest else { throw RuntimeError.message("sequence reused with different audio") }
            return entry.samples
        }
        let expected = (entry.lastSequence ?? -1) + 1
        guard sequence == expected else { throw RuntimeError.message("unexpected stream sequence; expected \(expected)") }
        return nil
    }

    func commitSequence(_ id: String, sequence: Int?, digest: Data) {
        guard let sequence else { return }
        entries[id]?.lastSequence = sequence
        entries[id]?.lastDigest = digest
    }

    /// Marks client-visible activity so the abandoned TTL does not reap a live stream.
    func touch(_ id: String) {
        guard entries[id] != nil else { return }
        entries[id]?.lastActivity = Date()
    }

    func generation(of id: String) -> Int? {
        entries[id]?.generation
    }

    func addedSamples(_ id: String, count: Int) -> Int {
        guard var entry = entries[id] else { return count }
        entry.samples += count
        entries[id] = entry
        return entry.samples
   }

    func normalize(_ id: String, input: AVAudioPCMBuffer) throws -> [Float] {
        guard var entry = entries[id], !entry.ended else { throw RuntimeError.message("stream is not active") }
        if entry.audioNormalizer == nil {
            entry.audioNormalizer = try AudioNormalizer(inputFormat: input.format)
        }
        let samples = try entry.audioNormalizer!.append(input)
        entries[id] = entry
        return samples
    }

    /// Serializes chunk conversion, worker submission, and end/cancel for one stream.
    /// Different stream ids remain independent.
    func acquireAudio(_ id: String) async throws {
        try Task.checkCancellation()
        guard var entry = entries[id], !entry.ended else { throw RuntimeError.message("stream is not active") }
        if !entry.audioBusy {
            entry.audioBusy = true
            entries[id] = entry
            if Task.isCancelled {
                releaseAudio(id)
                throw CancellationError()
            }
            return
        }
        guard entry.audioWaiters.count < Self.maxQueuedAudioRequests else {
            throw RuntimeError.message("too many concurrent audio pushes for stream; retry after the current push")
        }
        let waiterID = UUID()
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<AudioWaiterResult, Never>) in
                guard var current = entries[id], !current.ended else {
                    continuation.resume(returning: .cancelled)
                    return
                }
                current.audioWaiters.append(AudioWaiter(id: waiterID, continuation: continuation))
                entries[id] = current
            }
        } onCancel: {
            Task { await self.cancelAudioWaiter(id, waiterID: waiterID) }
        }
        guard case .acquired = result else {
            if Task.isCancelled { throw CancellationError() }
            throw RuntimeError.message("stream is not active")
        }
        if Task.isCancelled {
            releaseAudio(id)
            throw CancellationError()
        }
        guard let current = entries[id], !current.ended else {
            releaseAudio(id)
            throw RuntimeError.message("stream is not active")
        }
    }

    func releaseAudio(_ id: String) {
        guard var entry = entries[id], entry.audioBusy else { return }
        if entry.audioWaiters.isEmpty {
            entry.audioBusy = false
        } else {
            let next = entry.audioWaiters.removeFirst()
            entries[id] = entry
            next.continuation.resume(returning: .acquired)
            return
        }
        entries[id] = entry
    }

    private func cancelAudioWaiter(_ id: String, waiterID: UUID) {
        guard var entry = entries[id],
              let index = entry.audioWaiters.firstIndex(where: { $0.id == waiterID }) else { return }
        let waiter = entry.audioWaiters.remove(at: index)
        entries[id] = entry
        waiter.continuation.resume(returning: .cancelled)
    }

    func finishAudio(_ id: String) throws -> [Float] {
        guard var entry = entries[id], !entry.ended else { return [] }
        let tail = try entry.audioNormalizer?.finish() ?? []
        entry.audioNormalizer = nil
        entries[id] = entry
        return tail
    }

    func markEnded(_ id: String) {
        guard entries[id] != nil else { return }
        entries[id]!.ended = true
        entries[id]!.endedAt = Date()
        entries[id]!.audioNormalizer = nil
    }

    func isEnded(_ id: String) -> Bool {
        entries[id]?.ended ?? true
   }

    func remove(_ id: String) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        entry.audioWaiters.forEach { $0.continuation.resume(returning: .cancelled) }
    }

    func queuedAudioRequests(_ id: String) -> Int {
        entries[id]?.audioWaiters.count ?? 0
    }

    func count() -> Int {
        entries.count
    }

    func activeCount() -> Int {
        entries.values.filter { !$0.ended }.count
    }

    /// Drops ended sessions retained past the grace period and open sessions silent for the
    /// abandoned TTL, so health counts and memory fall. Returns both groups separately: ended
    /// ids keep their worker event buffers for late polls, abandoned ones are cancelled.
    func sweep(
        now: Date = Date(),
        grace: TimeInterval = SessionTable.endedGrace,
        abandonedTTL: TimeInterval = SessionTable.abandonedTTL
    ) -> (ended: [String], abandoned: [String]) {
        var endedRemoved: [String] = []
        var abandonedRemoved: [String] = []
        var retained: [String: Entry] = [:]
        for (id, entry) in entries {
            if entry.ended, let endedAt = entry.endedAt, now.timeIntervalSince(endedAt) >= grace {
                endedRemoved.append(id)
            } else if !entry.ended, !entry.audioBusy, now.timeIntervalSince(entry.lastActivity) >= abandonedTTL {
                abandonedRemoved.append(id)
            } else {
                retained[id] = entry
                continue
            }
            entry.audioWaiters.forEach { $0.continuation.resume(returning: .cancelled) }
        }
        entries = retained
        return (endedRemoved, abandonedRemoved)
    }
}
