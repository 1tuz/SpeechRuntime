import Foundation

/// Session ids this daemon has already forgotten. Late events from a retired session are dropped:
/// a recreated buffer would never be reaped, because its `ended` event had already been consumed.
struct RetiredSessions {
    static let ttl: TimeInterval = 900
    static let cap = 4096

    private var retired: [String: Date] = [:]

    var count: Int { retired.count }

    mutating func retire(_ id: String, now: Date = Date()) {
        retired[id] = now
        prune(now: now)
    }

    mutating func revive(_ id: String) {
        retired.removeValue(forKey: id)
    }

    func contains(_ id: String) -> Bool {
        retired[id] != nil
    }

    /// Keeps the table bounded and drops ids old enough that no worker event can still arrive.
    mutating func prune(now: Date = Date()) {
        for (id, at) in retired where now.timeIntervalSince(at) >= Self.ttl {
            retired.removeValue(forKey: id)
        }
        guard retired.count > Self.cap else { return }
        let ordered = retired.sorted { $0.value < $1.value }
        for (id, _) in ordered.prefix(ordered.count - Self.cap) {
            retired.removeValue(forKey: id)
        }
    }
}

/// Bounded per-session event history: at most `cap` events or `byteCap` estimated payload
/// bytes are retained and an ended session is reaped after `endedTTL`. Pure bookkeeping,
/// so it is unit-tested directly.
struct SessionEventBuffer {
    static let cap = 20_000
    static let byteCap = 8 * 1024 * 1024
    static let endedTTL: TimeInterval = 300

    private(set) var events: [WorkerClient.SessionEvent] = []
    private var sizes: [Int] = []
    private(set) var ended = false
    private(set) var endedAt: Date?

    /// Events dropped by a cap; `since` cursors below this index can no longer be honored.
    private(set) var droppedCount = 0

    var totalCount: Int { droppedCount + events.count }
    /// Estimated retained payload bytes, mirroring `events` element by element.
    private(set) var bufferedBytes = 0

    mutating func append(_ event: WorkerClient.SessionEvent) {
        events.append(event)
        let size = Self.estimateBytes(of: event)
        sizes.append(size)
        bufferedBytes += size
        // An event larger than the byte cap alone empties the buffer, including itself.
        while events.count > Self.cap || bufferedBytes > Self.byteCap {
            events.removeFirst()
            bufferedBytes -= sizes.removeFirst()
            droppedCount += 1
        }
        if event.name == "ended" { markEnded() }
    }

    /// One JSON encoding of the payload; the worker already produced these bytes once,
    /// so the estimate tracks what a poll would actually ship to the client.
    static func estimateBytes(of event: WorkerClient.SessionEvent) -> Int {
        let payload = (try? JSONSerialization.data(withJSONObject: event.data))?.count ?? 64
        return event.name.utf8.count + payload
    }

    mutating func markEnded(at date: Date = Date()) {
        if !ended {
            ended = true
            endedAt = date
        }
    }

    /// Events after `since`. A cursor that fell off the cap yields everything still retained.
    func slice(since: Int) -> (events: [WorkerClient.SessionEvent], next: Int) {
        if since < droppedCount {
            return (events, totalCount)
        }
        let index = since - droppedCount
        guard index < events.count else { return ([], totalCount) }
        return (Array(events[index...]), totalCount)
    }

    /// True once an ended session has been retained past its TTL and can be forgotten.
    func isExpired(now: Date = Date(), ttl: TimeInterval = SessionEventBuffer.endedTTL) -> Bool {
        guard ended, let endedAt else { return false }
        return now.timeIntervalSince(endedAt) >= ttl
    }
}
