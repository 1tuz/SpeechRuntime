import Foundation
import Network

public struct HTTPRequest: Sendable {
    public let method: String
    public let path: String
    public let query: [String: String]
    public let headers: [String: String]
    public let body: Data
    /// Set only by the HTTP parser after route normalization for admission.
    public let pathIsCanonical: Bool
    public let originalPath: String

    public init(method: String, path: String, query: [String: String], headers: [String: String],
                body: Data, pathIsCanonical: Bool = false, originalPath: String? = nil) {
        self.method = method
        self.path = path
        self.query = query
        self.headers = headers
        self.body = body
        self.pathIsCanonical = pathIsCanonical
        self.originalPath = originalPath ?? path
    }
}

public struct HTTPResponse: Sendable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data

    public init(status: Int = 200, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    public static func json(_ value: Any, status: Int = 200) -> HTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes]))
            ?? Data("{\"error\":\"encoding\"}".utf8)
        return HTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: data)
    }

    public static func error(_ message: String, status: Int) -> HTTPResponse {
        .json(["error": message], status: status)
    }

    static func resourceLimit(_ error: ResourceLimitError) -> HTTPResponse {
        var response = HTTPResponse.error(error.description, status: error.status)
        if let retryAfter = error.retryAfter { response.headers["Retry-After"] = retryAfter }
        return response
    }
}

/// Caps the number of request bodies and handlers the daemon can retain at once.
/// A lease follows a connection from accept through response transmission and releases once.
final class HTTPAdmissionGate: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var active = 0

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    var activeCount: Int {
        lock.lock(); defer { lock.unlock() }
        return active
    }

    func acquire() -> HTTPAdmissionLease? {
        lock.lock()
        guard active < capacity else {
            lock.unlock()
            return nil
        }
        active += 1
        lock.unlock()
        return HTTPAdmissionLease(gate: self)
    }

    fileprivate func release() {
        lock.lock()
        active = max(0, active - 1)
        lock.unlock()
    }
}

final class HTTPAdmissionLease: @unchecked Sendable {
    private let lock = NSLock()
    private var releaseAction: (@Sendable () -> Void)?
    private var released = false

    fileprivate init(gate: HTTPAdmissionGate) {
        releaseAction = { [weak gate] in gate?.release() }
    }

    fileprivate init(releaseAction: @escaping @Sendable () -> Void) {
        self.releaseAction = releaseAction
    }

    static func combining(_ leases: [HTTPAdmissionLease]) -> HTTPAdmissionLease {
        HTTPAdmissionLease(releaseAction: { leases.forEach { $0.release() } })
    }

    func release() {
        lock.lock()
        guard !released else { lock.unlock(); return }
        released = true
        let action = releaseAction
        releaseAction = nil
        lock.unlock()
        action?()
    }

    deinit { release() }
}

/// Reserves declared body bytes before the rest of the upload is received.
final class HTTPBodyAdmissionGate: @unchecked Sendable {
    private let lock = NSLock()
    private let capacityBytes: Int
    private var reserved = 0

    init(capacityBytes: Int) { self.capacityBytes = max(0, capacityBytes) }

    var reservedBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return reserved
    }

    func acquire(bytes: Int) -> HTTPAdmissionLease? {
        guard bytes >= 0, bytes <= capacityBytes else { return nil }
        lock.lock()
        guard reserved <= capacityBytes - bytes else { lock.unlock(); return nil }
        reserved += bytes
        lock.unlock()
        return HTTPAdmissionLease(releaseAction: { [weak self] in self?.release(bytes: bytes) })
    }

    private func release(bytes: Int) {
        lock.lock(); reserved = max(0, reserved - bytes); lock.unlock()
    }
}

/// Upload timeout can release a reservation acquired by a later receive callback.
final class HTTPBodyLeaseHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var lease: HTTPAdmissionLease?
    private var terminal = false

    var hasLease: Bool { lock.lock(); defer { lock.unlock() }; return lease != nil }

    @discardableResult
    func install(_ lease: HTTPAdmissionLease) -> Bool {
        lock.lock()
        guard !terminal else {
            lock.unlock()
            lease.release()
            return false
        }
        self.lease = lease
        lock.unlock()
        return true
    }

    func take() -> HTTPAdmissionLease? {
        lock.lock(); defer { lock.unlock() }
        terminal = true
        let lease = self.lease
        self.lease = nil
        return lease
    }

    func release() {
        lock.lock()
        terminal = true
        let lease = self.lease
        self.lease = nil
        lock.unlock()
        lease?.release()
    }
}

/// Mutable per-connection receive storage. Receive callbacks for one connection
/// are chained sequentially; keeping the growing Data behind a reference avoids
/// carrying a second live Data value through every callback (which would force
/// copy-on-write to recopy all previously received bytes on each append).
final class HTTPReceiveBuffer: @unchecked Sendable {
    private var storage = Data()

    var count: Int { storage.count }

    func append(_ data: Data?) {
        guard let data else { return }
        storage.append(data)
    }

    func snapshot() -> Data { storage }

    func reserveCapacity(_ minimumCapacity: Int) {
        guard minimumCapacity > storage.count else { return }
        storage.reserveCapacity(minimumCapacity)
    }
}

/// Minimal HTTP/1.1 server on loopback: one request per connection, `Content-Length` bodies.
///
/// Loopback clients are few (one per app) and requests are small except audio uploads, so a
/// dependency-free parser is enough and keeps the daemon a single small binary.
public final class HTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let handler: @Sendable (HTTPRequest) async -> HTTPResponse
    private let canonicalPath: @Sendable (String, String) -> String
    private let responseTimeoutOverride: TimeInterval?
    private let queue = DispatchQueue(label: "speech-runtime.http", attributes: .concurrent)
    // Audio requests can contain large bodies. Keep a small, process-wide number of them alive;
    // overload is rejected before the body buffer is allocated.
    private let connectionAdmission = HTTPAdmissionGate(capacity: 20)
    // Reserve slots for event long-polls and control/readiness calls so saturated audio uploads
    // cannot starve them. These permits are acquired after the complete request has been framed.
    private let eventAdmission = HTTPAdmissionGate(capacity: 4)
    private let controlAdmission = HTTPAdmissionGate(capacity: 2)
    private let requestAdmission = HTTPAdmissionGate(capacity: 8)
    private let bodyAdmission = HTTPBodyAdmissionGate(capacityBytes: Limits.aggregateBodyBytes)

    static var overloadedResponse: HTTPResponse {
        HTTPResponse(status: 503, headers: ["Content-Type": "application/json", "Retry-After": "1"],
                     body: Data("{\"error\":\"server is at its concurrent request limit\"}".utf8))
    }

    private func requestLease(for request: HTTPRequest) -> HTTPAdmissionLease? {
        if request.method == "GET", request.path == "/v1/streams/events" {
            return eventAdmission.acquire()
        }
        if request.path == "/health" || request.path == "/v1/models" || request.path == "/v1/capabilities" {
            return controlAdmission.acquire()
        }
        return requestAdmission.acquire()
    }

    public convenience init(port: UInt16, handler: @escaping @Sendable (HTTPRequest) async -> HTTPResponse) throws {
        try self.init(bindAddress: "127.0.0.1", port: port, canonicalPath: { _, path in path }, handler: handler)
    }

    public convenience init(bindAddress: String, port: UInt16,
                            canonicalPath: @escaping @Sendable (String, String) -> String = { _, path in path },
                            handler: @escaping @Sendable (HTTPRequest) async -> HTTPResponse) throws {
        try self.init(bindAddress: bindAddress, port: port, canonicalPath: canonicalPath,
                      responseTimeoutOverride: nil, handler: handler)
    }

    convenience init(port: UInt16, responseTimeoutOverride: TimeInterval?,
         handler: @escaping @Sendable (HTTPRequest) async -> HTTPResponse) throws {
        try self.init(bindAddress: "127.0.0.1", port: port, canonicalPath: { _, path in path },
                      responseTimeoutOverride: responseTimeoutOverride, handler: handler)
    }

    init(bindAddress: String, port: UInt16, canonicalPath: @escaping @Sendable (String, String) -> String,
         responseTimeoutOverride: TimeInterval?,
         handler: @escaping @Sendable (HTTPRequest) async -> HTTPResponse) throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw RuntimeError.message("invalid listener port \(port)")
        }
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(bindAddress), port: nwPort)
        self.listener = try NWListener(using: params)
        self.canonicalPath = canonicalPath
        self.responseTimeoutOverride = responseTimeoutOverride
        self.handler = handler
    }

    private func responseTimeout(for request: HTTPRequest) -> TimeInterval? {
        responseTimeoutOverride ?? Limits.asrResponseTimeout(request)
    }

    /// Hard limits for one loopback request. Clients are few and trusted-ish, but a malformed or
    /// hostile one must not make the daemon allocate without bound or hold a socket open forever.
    enum Limits {
        static let headerBytes = 32 * 1024
        static let headerCount = 100
        static let bodyBytes = 256 * 1024 * 1024
        static let aggregateBodyBytes = 256 * 1024 * 1024
        static let requestTimeout: TimeInterval = 30

        static func asrResponseTimeout(_ request: HTTPRequest) -> TimeInterval? {
            switch (request.method, request.path) {
            case ("POST", "/v1/tts/models/load"):
                return TtsHost.loadTimeout + 5
            case ("POST", "/v1/tts/synthesize"):
                // A cold synthesis may initialize the model before the inference request.
                return TtsHost.loadTimeout + TtsHost.synthesizeTimeout + 5
            case ("POST", "/v1/models/load"):
                return WorkerClient.unloadTimeout + WorkerClient.loadTimeout + 5
            case ("POST", "/v1/streams"):
                return WorkerClient.unloadTimeout + WorkerClient.loadTimeout + WorkerClient.openTimeout + 5
            case ("POST", "/v1/audio/transcriptions"):
                return WorkerClient.transcribeBudget + 5
            case ("POST", "/v1/audio/diarization"):
                return DiarizationHost.timeoutSeconds + 5
            default:
                return nil
            }
        }

        /// Only the long-pending diarization route gets
        /// handler-task cancellation on timeout/peer-close; every other request
        /// keeps the existing behavior.
        static func cancelsHandlerTask(_ request: HTTPRequest) -> Bool {
            switch (request.method, request.path) {
            case ("POST", "/v1/audio/diarization"),
                 ("POST", "/v1/tts/models/load"), ("POST", "/v1/tts/synthesize"):
                return true
            default:
                return false
            }
        }
    }

    public func start() {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            guard let lease = self.connectionAdmission.acquire() else {
                connection.start(queue: self.queue)
                self.write(HTTPServer.overloadedResponse,
                           to: connection, timeout: CancelableTimeout(nanoseconds: 1_000_000_000) {
                    connection.cancel()
                })
                return
            }
            connection.start(queue: self.queue)
            // A client that opened a socket and stalled would otherwise pin the connection (and
            // its buffer) until the peer goes away. `cancel` on a finished connection is a no-op.
            let uploadDeadline = DispatchTime.now() + Limits.requestTimeout
            let bodyLeaseHolder = HTTPBodyLeaseHolder()
            let timeout = CancelableTimeout(nanoseconds: UInt64(Limits.requestTimeout * 1_000_000_000)) {
                bodyLeaseHolder.release()
                lease.release()
                connection.cancel()
            }
            self.receive(on: connection, buffer: HTTPReceiveBuffer(), deadline: uploadDeadline, timeout: timeout,
                         connectionLease: lease, bodyLeaseHolder: bodyLeaseHolder)
        }
        listener.start(queue: queue)
    }

    public func stop() {
        listener.cancel()
    }

    private func receive(on connection: NWConnection, buffer: HTTPReceiveBuffer, deadline: DispatchTime,
                         timeout: CancelableTimeout, connectionLease: HTTPAdmissionLease,
                         bodyLeaseHolder: HTTPBodyLeaseHolder) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { bodyLeaseHolder.release(); connectionLease.release(); return }
            guard DispatchTime.now() < deadline else {
                bodyLeaseHolder.release(); connectionLease.release(); connection.cancel(); return
            }
            buffer.append(data)

            switch Self.parse(buffer.snapshot(), canonicalPath: self.canonicalPath) {
            case .ready(let parsed):
                if !bodyLeaseHolder.hasLease {
                    guard let reservation = self.bodyAdmission.acquire(bytes: parsed.contentLength) else {
                        connectionLease.release()
                        self.write(Self.overloadedResponse, to: connection, timeout: timeout)
                        return
                    }
                    guard bodyLeaseHolder.install(reservation) else {
                        connectionLease.release()
                        connection.cancel()
                        return
                    }
                    // The declared length has passed route and aggregate limits;
                    // reserve the rest once instead of repeatedly growing/copying
                    // the accumulator as upload fragments arrive.
                    buffer.reserveCapacity(parsed.headerByteCount + parsed.contentLength)
                }
                guard parsed.request.body.count >= parsed.contentLength else {
                    self.receive(on: connection, buffer: buffer, deadline: deadline, timeout: timeout,
                                 connectionLease: connectionLease, bodyLeaseHolder: bodyLeaseHolder)
                    return
                }
                guard let bodyLease = bodyLeaseHolder.take() else {
                    connectionLease.release()
                    self.write(Self.overloadedResponse, to: connection, timeout: timeout)
                    return
                }
                let request = parsed.request
                guard let requestLease = self.requestLease(for: request) else {
                    bodyLease.release()
                    connectionLease.release()
                    self.write(Self.overloadedResponse, to: connection, timeout: timeout)
                    return
                }
                // The route permit now owns the body and handler budget. Release the shorter
                // connection/upload slot so long polls and uploads do not reserve both lanes.
                connectionLease.release()
                let resourceLease = HTTPAdmissionLease.combining([requestLease, bodyLease])
                // Only the long-running diarization route gets a cancellable
                // handler task. The response timeout cancels both the task and the
                // connection (bounded lifetime: a peer that silently disappears cannot pin
                // the daemon's work longer than the route's budget; NWConnection state alone
                // may not surface a TCP FIN during a one-request-per-connection exchange).
                // The CLI subprocess is separately bounded by its own watchdog. ASR routes
                // keep their existing fire-and-forget behavior untouched.
                if Limits.cancelsHandlerTask(request), let seconds = self.responseTimeout(for: request) {
                    timeout.cancel()
                    let handlerTask = Task { await self.handler(request) }
                    let responseTimeout = CancelableTimeout(nanoseconds: UInt64(seconds * 1_000_000_000)) {
                        handlerTask.cancel()
                        connection.cancel()
                    }
                    connection.stateUpdateHandler = { state in
                        if case .ready = state {} else { handlerTask.cancel() }
                    }
                    Task {
                        let response = await handlerTask.value
                        connection.stateUpdateHandler = nil
                        guard !handlerTask.isCancelled else {
                            responseTimeout.cancel()
                            resourceLease.release()
                            connection.cancel()
                            return
                        }
                        self.write(response, to: connection, timeout: responseTimeout, lease: resourceLease)
                    }
                } else {
                    let responseTimeout: CancelableTimeout
                    if let seconds = self.responseTimeout(for: request) {
                        guard DispatchTime.now() < deadline else { connection.cancel(); return }
                        timeout.cancel()
                        responseTimeout = CancelableTimeout(nanoseconds: UInt64(seconds * 1_000_000_000)) {
                            connection.cancel()
                        }
                    } else {
                        responseTimeout = timeout
                    }
                    Task {
                        let response = await self.handler(request)
                        self.write(response, to: connection, timeout: responseTimeout, lease: resourceLease)
                    }
                }
                return
            case .rejected(let failure):
                // Reject before the body arrives: an oversized or malformed declaration is enough.
                bodyLeaseHolder.release()
                self.write(.error(failure.message, status: failure.status), to: connection, timeout: timeout, lease: connectionLease)
                return
            default:
                break
            }
            if isComplete || error != nil {
                timeout.cancel()
                bodyLeaseHolder.release()
                connectionLease.release()
                connection.cancel()
                return
            }
            self.receive(on: connection, buffer: buffer, deadline: deadline, timeout: timeout,
                         connectionLease: connectionLease, bodyLeaseHolder: bodyLeaseHolder)
        }
    }

    private func write(_ response: HTTPResponse, to connection: NWConnection, timeout: CancelableTimeout,
                       lease: HTTPAdmissionLease? = nil) {
        var head = "HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\n"
        head += "Content-Length: \(response.body.count)\r\n"
        head += "Connection: close\r\n"
        for (key, value) in response.headers {
            head += "\(key): \(value)\r\n"
        }
        head += "\r\n"
        var data = Data(head.utf8)
        data.append(response.body)
        connection.send(content: data, completion: .contentProcessed { _ in
            timeout.cancel()
            lease?.release()
            connection.cancel()
        })
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 202: return "Accepted"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 404: return "Not Found"
        case 409: return "Conflict"
        case 413: return "Payload Too Large"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return "Status"
        }
    }

    /// Parser verdicts. `incomplete` means "read more bytes"; the daemon never guesses a default
    /// for a value the client declared, and never dispatches a request it could not fully frame.
    enum ParseOutcome {
        case incomplete
        case ready(Parsed)
        case rejected(ParseFailure)
    }

    /// Framing errors the client can be told about. They are answered before the body is read.
    enum ParseFailure: Error, Equatable {
        case malformedRequestLine
        case malformedHeader
        case duplicateContentLength
        case invalidContentLength
        case unsupportedTransferEncoding
        case headersTooLarge
        case tooManyHeaders
        case bodyTooLarge

        var status: Int {
            switch self {
            case .unsupportedTransferEncoding: return 501
            case .bodyTooLarge: return 413
            case .headersTooLarge, .tooManyHeaders: return 431
            default: return 400
            }
        }

        var message: String {
            switch self {
            case .unsupportedTransferEncoding: return "transfer-encoding is not supported"
            case .bodyTooLarge: return "request body too large"
            case .headersTooLarge: return "request headers too large"
            case .tooManyHeaders: return "too many headers"
            case .duplicateContentLength: return "conflicting content-length headers"
            case .invalidContentLength: return "invalid content-length header"
            case .malformedHeader: return "malformed header line"
            case .malformedRequestLine: return "malformed request line"
            }
        }
    }

    struct Parsed {
        var request: HTTPRequest
        var contentLength: Int
        var headerByteCount: Int
    }

    static func parse(_ buffer: Data,
                      canonicalPath: (String, String) -> String = { _, path in path }) -> ParseOutcome {
        let separator = Data([13, 10, 13, 10])
        guard let range = buffer.range(of: separator) else {
            // No header terminator yet: bounded so a client cannot grow the buffer forever.
            return buffer.count > Limits.headerBytes ? .rejected(.headersTooLarge) : .incomplete
        }
        // A block that arrives *with* its terminator in one burst skips the unterminated-prefix
        // check below, so the limit has to be applied to the framed head as well; otherwise an
        // oversized header block is parsed and dispatched instead of answered with 431.
        if buffer.distance(from: buffer.startIndex, to: range.lowerBound) > Limits.headerBytes {
            return .rejected(.headersTooLarge)
        }
        let headData = buffer[buffer.startIndex..<range.lowerBound]
        guard let head = String(data: headData, encoding: .utf8) else {
            return .rejected(.malformedRequestLine)
        }
        var lines = head.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return .rejected(.malformedRequestLine)
        }
        lines.removeFirst()
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return .rejected(.malformedRequestLine) }
        if parts.count >= 3, !parts[2].hasPrefix("HTTP/1.") {
            return .rejected(.malformedRequestLine)
        }
        let method = String(parts[0])
        let target = String(parts[1])
        let split = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let path = canonicalPath(method, String(split[0]))
        var query: [String: String] = [:]
        if split.count > 1 {
            for pair in split[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let key = String(kv[0]).removingPercentEncoding ?? String(kv[0])
                let value = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
                query[key] = value
            }
        }
        guard lines.count <= Limits.headerCount else { return .rejected(.tooManyHeaders) }

        var headers: [String: String] = [:]
        var contentLength: Int?
        for line in lines where !line.isEmpty {
            // Obsolete line folding: continuation lines are ambiguous with the terminator.
            if line.hasPrefix(" ") || line.hasPrefix("\t") { return .rejected(.malformedHeader) }
            guard let colon = line.firstIndex(of: ":") else { return .rejected(.malformedHeader) }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let isToken = !key.isEmpty && key.allSatisfy { char in
                char.isASCII && (char.isLetter || char.isNumber || "-_".contains(char))
            }
            guard isToken else { return .rejected(.malformedHeader) }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            // Chunked framing would need a different body reader; refuse instead of misreading it.
            if key == "transfer-encoding" { return .rejected(.unsupportedTransferEncoding) }
            if key == "content-length" {
                // Digits only: `Int("+5")` and `Int(" 5")` would otherwise be accepted silently.
                let digits = !value.isEmpty && value.allSatisfy { $0.isASCII && $0.isNumber }
                guard digits, let declared = Int(value) else { return .rejected(.invalidContentLength) }
                if let existing = contentLength, existing != declared {
                    return .rejected(.duplicateContentLength)
                }
                contentLength = declared
            }
            headers[key] = value
        }
        let length = contentLength ?? 0
        let limit = Router.bodyLimit(for: method, path: path)
        guard length <= limit else { return .rejected(.bodyTooLarge) }
        let bodyStart = range.upperBound
        let available = buffer.distance(from: bodyStart, to: buffer.endIndex)
        let body = available >= length ? buffer[bodyStart..<buffer.index(bodyStart, offsetBy: length)] : Data()
        return .ready(Parsed(
            request: HTTPRequest(method: method, path: path, query: query, headers: headers,
                                 body: Data(body), pathIsCanonical: true, originalPath: String(split[0])),
            contentLength: length,
            headerByteCount: buffer.distance(from: buffer.startIndex, to: bodyStart)
        ))
    }
}
