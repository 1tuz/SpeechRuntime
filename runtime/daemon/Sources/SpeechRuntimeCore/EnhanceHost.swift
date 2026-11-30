import Foundation

/// Hosts the NDJSON `sr-enhance` sidecar (LocalVQE speech enhancement). The
/// daemon owns at most one such process, started lazily on first use, so a
/// client that never asks for enhancement pays nothing. The sidecar protocol
/// is line-delimited JSON with `{"id":N,"op":…}` requests and
/// `{"id":N,"ok":{…}}` / `{"id":N,"error":"…"}` replies, matched on the
/// numeric id because replies may arrive out of order.
public actor EnhanceHost {
    private struct Pending {
        let continuation: CheckedContinuation<[String: Any], Error>
        var timer: CancelableTimeout?
    }

    /// Per-stream bookkeeping; the samples live inside the sidecar.
    private struct Stream {
        var lastUse: Date
    }

    public static let modelName = "local-vqe"
    public static let engine = "localvqe-v1.3-4.8M-16ms"
    static let maxPendingRequests = 16
    static let loadTimeout: TimeInterval = 120
    static let requestTimeout: TimeInterval = 120
    public static let maxOneShotSamples = 16_000 * 600
    public static let maxPushSamples = 16_000 * 60
    static let streamIdleSeconds: TimeInterval = 900

    /// Files every compiled LocalVQE bundle must contain; the sidecar re-checks
    /// the content against its compiled-in pins before answering `load`.
    private static let bundleFiles = [
        "analytics/coremldata.bin", "coremldata.bin", "model.mil", "weights/weight.bin",
    ]

    public let binaryPath: String
    private let log: @Sendable (String) -> Void
    /// The component's flock file; injectable so tests never touch the installed layout.
    private let lockURL: URL
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var reader: Task<Void, Never>?
    private var stderrReader: Task<Void, Never>?
    private var nextID: UInt64 = 1
    private var generation = 0
    private var pending: [UInt64: Pending] = [:]
    var pendingRequestCount: Int { pending.count }
    var activeWireRequestCount: Int { activeWireRequests.count }
    private var loadedBundle: URL?
    private var loadedEngine: String?
    /// A load in flight; the actor suspends inside the `load` request, so
    /// concurrent first callers serialize on this instead of racing
    /// `unload` + `load` against different bundles.
    private var loadFlight: Task<Void, Error>?
    private var loadFlightID = 0
    /// `flock` descriptor held LOCK_EX for the whole time the model is resident:
    /// an installer publishing or removing the bundle fails fast instead of
    /// racing an inference.
    private var lockFD: Int32 = -1
    private var streams: [String: Stream] = [:]
    private var restarts = 0
    /// Requests still executing in the child, including canceled/timed-out waiters.
    /// The sidecar has no cancellation operation, so only a reply or process exit
    /// releases this admission and model-use pin.
    private var activeWireRequests: Set<UInt64> = []
    private var lastActivity = Date()
    /// True while the daemon itself is shutting the sidecar down: an intentional
    /// stop must never take the crash path that fails requests and frees the lock.
    private var intentionalStop = false

    public init(
        binaryPath: String, lockURL: URL = Paths.localVqeLock,
        log: @escaping @Sendable (String) -> Void
    ) {
        self.binaryPath = (binaryPath as NSString).expandingTildeInPath
        self.lockURL = lockURL
        self.log = log
    }

    /// Structural availability of the compiled bundle: the installer either
    /// published all four pinned files or none. Checked before any IPC.
    public nonisolated static func isModelAvailable(_ bundle: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: bundle.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return false }
        for relative in bundleFiles {
            let path = bundle.appendingPathComponent(relative).path
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
                  !isDirectory.boolValue,
                  (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int ?? 0).map({ $0 > 0 }) ?? false
            else { return false }
        }
        return true
    }

    /// Decodes base64 little-endian float32 with `copyBytes`: an enhanced minute
    /// of audio is several MB and must not be copied through `Data` slicing.
    static func decodeSamples(_ raw: Any?) throws -> [Float] {
        guard let encoded = raw as? String, let data = Data(base64Encoded: encoded) else {
            throw RuntimeError.message("speech enhancement sidecar returned no samples")
        }
        guard data.count % 4 == 0 else {
            throw RuntimeError.message("speech enhancement sidecar returned a broken sample buffer")
        }
        var samples = [Float](repeating: 0, count: data.count / 4)
        _ = samples.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return samples
    }

    // MARK: - Process

    private func ensureStarted() throws {
        if let process, process.isRunning { return }
        guard FileManager.default.isExecutableFile(atPath: binaryPath) else {
            throw RuntimeError.message(
                "speech enhancement sidecar not found at \(binaryPath); reinstall the application or set enhancement.binary")
        }
        stop()
        intentionalStop = false
        let child = Process()
        child.executableURL = URL(fileURLWithPath: binaryPath)
        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        child.standardInput = input
        child.standardOutput = output
        child.standardError = errors
        try child.run()
        generation += 1
        let startedGeneration = generation
        process = child
        stdinHandle = input.fileHandleForWriting
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        lastActivity = Date()

        // `FileHandle.bytes.lines` can hold a complete line for tens of seconds on a
        // pipe, which turns into spurious request timeouts. Read the pipe on its own
        // thread and hand ordered lines to the actor through an unbounded stream.
        let (lines, continuation) = AsyncStream<String>.makeStream(bufferingPolicy: .unbounded)
        let stdoutHandle = output.fileHandleForReading
        let thread = Thread {
            var buffer = Data()
            while true {
                var ended = false
                autoreleasepool {
                    let chunk = stdoutHandle.availableData
                    if chunk.isEmpty {
                        ended = true
                        return
                    }
                    buffer.append(chunk)
                    while let newline = buffer.firstIndex(of: 0x0A) {
                        let line = String(decoding: buffer[..<newline], as: UTF8.self)
                        buffer.removeSubrange(buffer.startIndex...newline)
                        continuation.yield(line)
                    }
                }
                if ended { break }
            }
            continuation.finish()
        }
        thread.stackSize = 1 << 20
        thread.start()
        reader = Task { [weak self] in
            for await line in lines {
                guard let self else { return }
                await self.handle(line: line, generation: startedGeneration)
            }
            await self?.processExited(generation: startedGeneration)
        }
        let log = self.log
        let errorHandle = errors.fileHandleForReading
        stderrReader = Task {
            do {
                for try await line in errorHandle.bytes.lines {
                    // Sidecar stderr is not a trusted log channel: it may carry file
                    // paths or panic payloads, never sample content, but size plus
                    // existence answers "did the child complain" without copying it.
                    log("enhance stderr: \(line.utf8.count) B")
                }
            } catch {}
        }
        log("enhance sidecar started \(binaryPath) pid=\(child.processIdentifier)")
    }

    public func stop() {
        intentionalStop = true
        generation += 1
        reader?.cancel()
        stderrReader?.cancel()
        stdinHandle?.closeFile()
        stdinHandle = nil
        if let process {
            process.terminate()
            _ = WorkerClient.exitStatus(of: process)
        }
        process = nil
        activeWireRequests.removeAll()
        failPending("enhancement sidecar stopped")
        clearResident()
    }

    /// Crash path: every waiter learns the sidecar is gone, streams and the
    /// asset lock are released, and the next request starts a fresh process.
    private func processExited(generation: Int) {
        guard generation == self.generation, !intentionalStop, process != nil else { return }
        let code = WorkerClient.exitStatus(of: process) ?? -1
        process = nil
        stdinHandle = nil
        activeWireRequests.removeAll()
        failPending("enhancement sidecar exited during the request")
        clearResident()
        log("enhancement sidecar exited with status \(code)")
        restarts += 1
    }

    private func failPending(_ message: String) {
        let waiting = pending
        pending.removeAll()
        activeWireRequests.removeAll()
        for (_, entry) in waiting {
            entry.timer?.cancel()
            entry.continuation.resume(throwing: RuntimeError.message(message))
        }
    }

    /// Drops the resident-model bookkeeping and the asset lock. The sidecar
    /// closes its streams when the model unloads or the process dies.
    private func clearResident() {
        loadedBundle = nil
        loadedEngine = nil
        streams.removeAll()
        releaseLock()
    }

    private func releaseLock() {
        guard lockFD >= 0 else { return }
        flock(lockFD, LOCK_UN)
        close(lockFD)
        lockFD = -1
    }

    // MARK: - Protocol

    /// Internal (not private) so the plumbing tests can pin down id matching.
    func request(_ payload: [String: Any], timeout: TimeInterval) async throws -> [String: Any] {
        try ensureStarted()
        try Task.checkCancellation()
        guard let stdinHandle else {
            throw RuntimeError.message("speech enhancement sidecar is not running")
        }
        guard activeWireRequests.count < Self.maxPendingRequests else {
            throw ResourceLimitError("enhancement sidecar request limit reached; retry when capacity is available")
        }
        let id = nextID
        nextID += 1
        var body = payload
        body["id"] = id
        let data = try JSONSerialization.data(withJSONObject: body)
        lastActivity = Date()
        activeWireRequests.insert(id)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[String: Any], Error>) in
                pending[id] = Pending(continuation: continuation, timer: nil)
                do {
                    try stdinHandle.write(contentsOf: data + Data([0x0A]))
                } catch {
                    // EPIPE means the child died before reading the request: take the
                    // crash path so the caller sees the sidecar loss, not a socket error.
                    let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError ?? (error as NSError)
                    if process?.isRunning == false || (underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(EPIPE)) {
                        processExited(generation: generation)
                    } else {
                        activeWireRequests.remove(id)
                        pending.removeValue(forKey: id)?.continuation.resume(throwing: error)
                    }
                    return
                }
                let timer = CancelableTimeout(nanoseconds: UInt64(max(timeout, 0) * 1_000_000_000)) { [weak self] in
                    guard let self else { return }
                    Task { await self.fireTimeout(id: id, seconds: timeout) }
                }
                if var entry = pending[id] {
                    entry.timer = timer
                    pending[id] = entry
                } else {
                    timer.cancel()
                }
            }
        } onCancel: {
            // Detach the caller; the sidecar has no wire-cancel operation, so the
            // active-work pin stays until a reply or process exit.
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UInt64) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        entry.timer?.cancel()
        entry.continuation.resume(throwing: CancellationError())
    }

    /// Timeout path: the timer only fires when the waiter is still registered, so
    /// a reply that won the race cancels the timer instead of racing the reply.
    private func fireTimeout(id: UInt64, seconds: TimeInterval) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        entry.timer?.cancel()
        log("enhance timeout [\(id)] after \(Int(seconds)) s")
        entry.continuation.resume(
            throwing: RuntimeError.message("speech enhancement request timed out after \(Int(seconds)) s"))
    }

    private func handle(line: String, generation: Int) {
        guard generation == self.generation else { return }
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = (object["id"] as? NSNumber)?.uint64Value
        else {
            // Metadata only: a late or duplicated reply must not leak its payload to the log.
            let id = ((try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any])?["id"] as? NSNumber ?? 0
            log("enhance reply without waiter: id=\(id) bytes=\(line.utf8.count)")
            return
        }
        activeWireRequests.remove(id)
        guard let entry = pending.removeValue(forKey: id) else {
            log("enhance reply without waiter: id=\(id) bytes=\(line.utf8.count)")
            return
        }
        entry.timer?.cancel()
        if let ok = object["ok"] as? [String: Any] {
            entry.continuation.resume(returning: ok)
        } else {
            entry.continuation.resume(
                throwing: RuntimeError.message(object["error"] as? String ?? "speech enhancement sidecar error"))
        }
    }

    // MARK: - Model lifecycle

    /// Loads `bundle` if it is not already resident. Concurrent callers serialize
    /// on `loadFlight` and re-check afterwards.
    public func ensureLoaded(bundle: URL) async throws {
        while loadedBundle != bundle || process?.isRunning != true {
            if let flight = loadFlight {
                try await flight.value
                continue
            }
            loadFlightID += 1
            let flightID = loadFlightID
            let flight = Task { try await self.performLoad(bundle: bundle, flightID: flightID) }
            loadFlight = flight
            try await flight.value
        }
        lastActivity = Date()
    }

    /// `unload` first, then the exclusive asset lock, then `load`. The lock stays
    /// held while the model is resident; a failing `load` releases it and rethrows
    /// the sidecar's verification message.
    private func performLoad(bundle: URL, flightID: Int) async throws {
        try ensureStarted()
        let startingGeneration = generation
        defer {
            if loadFlightID == flightID { loadFlight = nil }
        }
        if loadedBundle != nil {
            guard activeWireRequests.isEmpty, streams.isEmpty else {
                throw ResourceLimitError("speech enhancement is in use; retry when capacity is available")
            }
            _ = try await request(["op": "unload"], timeout: Self.requestTimeout)
            guard startingGeneration == generation, process?.isRunning == true else {
                throw RuntimeError.message("enhancement sidecar restarted during model unload")
            }
            clearResident()
        }
        // The installer normally created the component directory; a configured
        // override may point elsewhere, so its parent is created on demand.
        try? FileManager.default.createDirectory(
            at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw RuntimeError.message("could not open the LocalVQE asset lock")
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw RuntimeError.message("LocalVQE assets are being updated")
        }
        lockFD = fd
        do {
            let result = try await request(
                ["op": "load", "path": bundle.path], timeout: Self.loadTimeout)
            guard startingGeneration == generation, process?.isRunning == true else {
                throw RuntimeError.message("enhancement sidecar restarted during model load")
            }
            loadedBundle = bundle
            loadedEngine = (result["engine"] as? String) ?? Self.engine
        } catch {
            loadedBundle = nil
            loadedEngine = nil
            releaseLock()
            throw error
        }
    }

    public func unload() async throws -> [String: Any] {
        guard activeWireRequests.isEmpty, streams.isEmpty else {
            throw ResourceLimitError("speech enhancement is in use; retry when capacity is available")
        }
        guard process?.isRunning == true, loadedBundle != nil else {
            clearResident()
            return ["loaded": false]
        }
        let startingGeneration = generation
        let result = try await request(["op": "unload"], timeout: Self.requestTimeout)
        guard startingGeneration == generation, process?.isRunning == true else {
            throw RuntimeError.message("enhancement sidecar restarted during unload")
        }
        clearResident()
        return result
    }

    /// Unloads the resident model after `idleSeconds` without activity. Never
    /// while a request is in flight or a stream is open: an open stream is a
    /// client's session even when it is silent, and it is swept by
    /// `streamIdleSeconds` on its own. Failures are logged and retried next sweep.
    public func unloadIdle() async {
        guard process?.isRunning == true, loadedBundle != nil, streams.isEmpty, activeWireRequests.isEmpty else { return }
        do {
            _ = try await request(["op": "unload"], timeout: Self.requestTimeout)
            clearResident()
        } catch {
            log("idle enhancement unload failed, will retry: \(error)")
        }
    }

    /// Seconds since the last enhancement request (load, one-shot or stream push).
    public var idleSeconds: TimeInterval { Date().timeIntervalSince(lastActivity) }

    // MARK: - One-shot

    public func enhance(mic: [Float], reference: [Float]?, bundle: URL) async throws
        -> (samples: [Float], inferenceMs: Double) {
        guard !mic.isEmpty else { throw RuntimeError.message("empty audio") }
        try await ensureLoaded(bundle: bundle)
        var payload: [String: Any] = ["op": "enhance", "pcm": WorkerClient.encode(mic)]
        if let reference { payload["reference"] = WorkerClient.encode(reference) }
        let result = try await request(payload, timeout: Self.requestTimeout)
        return (
            try Self.decodeSamples(result["samples"]),
            (result["inference_ms"] as? NSNumber)?.doubleValue ?? 0
        )
    }

    // MARK: - Streams

    public func streamOpen(bundle: URL) async throws -> String {
        try await ensureLoaded(bundle: bundle)
        let id = UUID().uuidString
        _ = try await request(["op": "stream_open", "stream": id], timeout: Self.requestTimeout)
        streams[id] = Stream(lastUse: Date())
        return id
    }

    public func streamAudio(id: String, mic: [Float], reference: [Float]?) async throws
        -> (samples: [Float], inferenceMs: Double) {
        guard streams[id] != nil else {
            throw RuntimeError.message("unknown enhancement stream \(id)")
        }
        var payload: [String: Any] = [
            "op": "stream_audio", "stream": id, "pcm": WorkerClient.encode(mic),
        ]
        if let reference { payload["reference"] = WorkerClient.encode(reference) }
        let result = try await request(payload, timeout: Self.requestTimeout)
        streams[id]?.lastUse = Date()
        return (
            try Self.decodeSamples(result["samples"]),
            (result["inference_ms"] as? NSNumber)?.doubleValue ?? 0
        )
    }

    /// Flushes the stream's tail and forgets it: the sidecar removes it on flush.
    public func streamEnd(id: String) async throws -> [Float] {
        guard streams[id] != nil else {
            throw RuntimeError.message("unknown enhancement stream \(id)")
        }
        let result = try await request(["op": "stream_flush", "stream": id], timeout: Self.requestTimeout)
        streams.removeValue(forKey: id)
        return try Self.decodeSamples(result["samples"])
    }

    /// Best-effort close: the caller is done with the stream either way.
    public func streamCancel(id: String) async {
        guard streams.removeValue(forKey: id) != nil else { return }
        guard process?.isRunning == true else { return }
        _ = try? await closeStream(id: id)
    }

    public func activeStreams() -> Int {
        streams.count
    }

    private func closeStream(id: String) async throws -> [String: Any] {
        try await request(["op": "stream_close", "stream": id], timeout: Self.requestTimeout)
    }

    /// `stats()` must stay a local snapshot, so stale streams are forgotten here
    /// and their sidecar halves are closed best-effort in the background.
    private func sweepStaleStreams() {
        let now = Date()
        for (id, stream) in streams where now.timeIntervalSince(stream.lastUse) >= Self.streamIdleSeconds {
            streams.removeValue(forKey: id)
            guard process?.isRunning == true else { continue }
            Task {
                _ = try? await self.closeStream(id: id)
            }
        }
    }

    /// Local-state snapshot only: never starts the process, never sends a request.
    public func stats() -> [String: Any] {
        sweepStaleStreams()
        return [
            "loaded": loadedBundle != nil,
            "pid": process?.processIdentifier ?? -1,
            "restarts": restarts,
            "streams": streams.count,
            "engine": loadedEngine ?? NSNull(),
        ]
    }
}
