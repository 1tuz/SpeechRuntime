import Foundation

/// Replies are matched on the caller's thread so a reply can never race the registration of the
/// continuation that is waiting for it. Each entry owns its timeout task, so a reply cancels the
/// timer instead of leaving a stray task asleep for the whole timeout window.
final class PendingReplies: @unchecked Sendable {
    private let cap: Int
    private let lock = NSLock()
    private var map: [UInt64: Entry] = [:]
    /// Ids whose caller was cancelled before the registration landed. Bounded: entries are
    /// consumed by `insert` or by a late `take`.
    private var cancelled: Set<UInt64> = []

    private struct Entry {
        var continuation: CheckedContinuation<[String: Any], Error>
        var timer: CancelableTimeout?
    }

    init(cap: Int = 256) {
        self.cap = max(1, cap)
    }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return map.count
    }

    /// False when the caller already cancelled: the continuation must be resumed by the caller.
    func insert(_ id: UInt64, _ continuation: CheckedContinuation<[String: Any], Error>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled.remove(id) != nil { return false }
        guard map.count < cap else { return false }
        map[id] = Entry(continuation: continuation, timer: nil)
        return true
    }

    /// Arms the timeout after registration. A reply that raced the registration cancels the timer
    /// immediately instead of leaving a live task behind.
    func arm(_ id: UInt64, _ timer: CancelableTimeout) {
        lock.lock()
        let entry = map[id]
        if map[id] != nil { map[id]!.timer = timer }
        lock.unlock()
        if entry == nil { timer.cancel() }
    }

    func take(_ id: UInt64) -> CheckedContinuation<[String: Any], Error>? {
        lock.lock()
        let entry = map.removeValue(forKey: id)
        cancelled.remove(id)
        lock.unlock()
        entry?.timer?.cancel()
        return entry?.continuation
    }

    /// Cancellation path: returns the waiter to resume, or marks the id for a registration that
    /// has not landed yet.
    func abandon(_ id: UInt64) -> CheckedContinuation<[String: Any], Error>? {
        lock.lock()
        let entry = map.removeValue(forKey: id)
        if entry == nil, cancelled.count < 4096 { cancelled.insert(id) }
        lock.unlock()
        entry?.timer?.cancel()
        return entry?.continuation
    }

    func failAll(_ message: String) {
        _ = failAll(RuntimeError.message(message))
    }

    func failAll(_ error: Error) -> [UInt64] {
        lock.lock()
        let waiting = map
        map.removeAll()
        cancelled.removeAll()
        lock.unlock()
        for (_, entry) in waiting {
            entry.timer?.cancel()
            entry.continuation.resume(throwing: error)
        }
        return Array(waiting.keys)
    }
}

/// One-shot timer whose cancellation is guaranteed not to fall through into the timeout action.
/// `Task.sleep` throws on cancellation, so a cancelled timer's action never runs.
final class CancelableTimeout: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var fired = false

    init(nanoseconds: UInt64, action: @escaping @Sendable () -> Void) {
        task = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch {
                return
            }
            guard let self, self.claim() else { return }
            action()
        }
    }

    private func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if fired { return false }
        fired = true
        return true
    }

    func cancel() {
        lock.lock()
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    var didFire: Bool {
        lock.lock(); defer { lock.unlock() }
        return fired
    }
}

/// Parked long polls, keyed by session so an event for one session does not wake every client, and
/// bounded so abandoned polls cannot pin unbounded continuations.
final class WaiterTable: @unchecked Sendable {
    let cap: Int
    private let lock = NSLock()
    private var entries: [UInt64: Entry] = [:]
    private var next: UInt64 = 1

    private struct Entry {
        let session: String
        var continuation: CheckedContinuation<Void, Never>
        var timer: CancelableTimeout?
    }

    init(cap: Int = 256) {
        self.cap = cap
    }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return entries.count
    }

    var isFull: Bool { count >= cap }

    /// Registers a waiter; returns nil when the table is at its cap (caller must resume at once).
    func add(session: String, continuation: CheckedContinuation<Void, Never>) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        guard entries.count < cap else { return nil }
        let id = next
        next += 1
        entries[id] = Entry(session: session, continuation: continuation, timer: nil)
        return id
    }

    func arm(_ id: UInt64, _ timer: CancelableTimeout) {
        lock.lock()
        let known = entries[id] != nil
        if known { entries[id]!.timer = timer }
        lock.unlock()
        if !known { timer.cancel() }
    }

    /// Wakes waiters for one session, or all of them when `session` is nil.
    func wake(session: String?) {
        lock.lock()
        var woken: [Entry] = []
        for (id, entry) in entries where session == nil || entry.session == session {
            woken.append(entry)
            entries.removeValue(forKey: id)
        }
        lock.unlock()
        for entry in woken {
            entry.timer?.cancel()
            entry.continuation.resume()
        }
    }

    /// Timer path: the waiter must be released even though no event arrived.
    func expire(_ id: UInt64) {
        lock.lock()
        let entry = entries.removeValue(forKey: id)
        lock.unlock()
        entry?.timer?.cancel()
        entry?.continuation.resume()
    }
}

/// Byte budget shared by the stdout reader thread and its actor consumer.
final class WorkerStdoutBudget: @unchecked Sendable {
    private let limit: Int
    private let lock = NSLock()
    private var reserved = 0

    init(limit: Int) { self.limit = max(0, limit) }

    func reserve(_ bytes: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard bytes >= 0, bytes <= limit - reserved else { return false }
        reserved += bytes
        return true
    }

    func release(_ bytes: Int) {
        lock.lock(); defer { lock.unlock() }
        reserved = max(0, reserved - bytes)
    }
}

/// Op names live outside the actor so the request-timeout task can clear them without a hop.
final class OpNames: @unchecked Sendable {
    private let lock = NSLock()
    private var map: [UInt64: String] = [:]

    func insert(_ id: UInt64, _ op: String) {
        lock.lock()
        map[id] = op
        lock.unlock()
    }

    func take(_ id: UInt64) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return map.removeValue(forKey: id)
    }
}
