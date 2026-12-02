import XCTest
@testable import SpeechRuntimeCore

private actor HTTPRequestBlocker {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var cancellations = 0

    var waitingCount: Int { continuations.count }
    var cancellationCount: Int { cancellations }

    func wait() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuations.append($0) }
        } onCancel: {
            Task { await self.noteCancellation() }
        }
    }

    private func noteCancellation() {
        cancellations += 1
    }

    func releaseAll() {
        let waiting = continuations
        continuations.removeAll()
        waiting.forEach { $0.resume() }
    }
}

final class HTTPAdmissionTests: XCTestCase {
    func testAdmissionRejectsAtCapacityAndReleasesOnce() {
        let gate = HTTPAdmissionGate(capacity: 2)

        let first = gate.acquire()
        let second = gate.acquire()

        XCTAssertNotNil(first)
        XCTAssertNotNil(second)
        XCTAssertNil(gate.acquire(), "the number of admitted connections must stay bounded")
        XCTAssertEqual(gate.activeCount, 2)

        first?.release()
        first?.release()
        XCTAssertEqual(gate.activeCount, 1, "release must be idempotent")
        XCTAssertNotNil(gate.acquire())
    }

    func testResourceLimitResponsesSeparateRetryableCapacityFromPermanentSize() {
        let capacityError = ResourceLimitError("capacity unavailable")
        XCTAssertEqual(capacityError.localizedDescription, "capacity unavailable")
        let busy = HTTPResponse.resourceLimit(capacityError)
        XCTAssertEqual(busy.status, 503)
        XCTAssertEqual(busy.headers["Retry-After"], "1")

        let tooLarge = HTTPResponse.resourceLimit(ResourceLimitError("normalized audio is too large", status: 413,
                                                                     retryAfter: nil))
        XCTAssertEqual(tooLarge.status, 413)
        XCTAssertNil(tooLarge.headers["Retry-After"])
    }

    func testDeclaredBodiesReserveAggregateBytesBeforeUpload() {
        let mebibyte = 1024 * 1024
        let gate = HTTPBodyAdmissionGate(capacityBytes: 512 * mebibyte)
        func declaredBodyLease() -> HTTPAdmissionLease? {
            let header = Data("POST /v1/audio/transcriptions HTTP/1.1\r\nContent-Length: \(256 * mebibyte)\r\n\r\n".utf8)
            guard case .ready(let parsed) = HTTPServer.parse(header), parsed.request.body.isEmpty else {
                XCTFail("headers alone must expose the declared body size before upload")
                return nil
            }
            return gate.acquire(bytes: parsed.contentLength)
        }

        let first = declaredBodyLease()
        XCTAssertEqual(gate.reservedBytes, 256 * mebibyte)
        let second = declaredBodyLease()
        XCTAssertEqual(gate.reservedBytes, 512 * mebibyte)
        XCTAssertNil(declaredBodyLease(), "partial uploads must reserve their declared full size")

        first?.release()
        XCTAssertEqual(gate.reservedBytes, 256 * mebibyte)
        let replacement = gate.acquire(bytes: 256 * mebibyte)
        XCTAssertNotNil(replacement)
        second?.release()
        XCTAssertEqual(gate.reservedBytes, 256 * mebibyte)
        replacement?.release()
        XCTAssertEqual(gate.reservedBytes, 0)
    }

    func testSocketAdmissionKeepsPermitUntilCancelledHandlerActuallyExits() async throws {
        let blocker = HTTPRequestBlocker()
        let port = UInt16.random(in: 50_000...60_000)
        let server = try HTTPServer(port: port, responseTimeoutOverride: 0.05) { _ in
            await blocker.wait()
            return .json(["ok": true])
        }
        server.start()
        defer { server.stop() }

        let url = URL(string: "http://127.0.0.1:\(port)/v1/audio/diarization")!
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 16
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        func request() async throws -> (Int, String?) {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpBody = Data()
            let (_, response) = try await session.data(for: request)
            let http = try XCTUnwrap(response as? HTTPURLResponse)
            return (http.statusCode, http.value(forHTTPHeaderField: "Retry-After"))
        }

        var tasks: [Task<(Int, String?), Error>] = []
        for _ in 0..<8 { tasks.append(Task { try await request() }) }
        let deadline = Date().addingTimeInterval(5)
        while await blocker.waitingCount < 8, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let firstWaitingCount = await blocker.waitingCount
        XCTAssertEqual(firstWaitingCount, 8, "all request slots should be occupied")

        // The server times out and cancels these handlers; the handler intentionally ignores
        // cancellation while parked, so its request and body permits must remain held.
        let cancellationDeadline = Date().addingTimeInterval(2)
        while await blocker.cancellationCount < 8, Date() < cancellationDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let cancellationCount = await blocker.cancellationCount
        XCTAssertEqual(cancellationCount, 8, "the server should cancel every timed-out handler")
        let (status, retryAfter) = try await request()
        XCTAssertEqual(status, 503)
        XCTAssertEqual(retryAfter, "1")
        let waitingAfterCancel = await blocker.waitingCount
        XCTAssertEqual(waitingAfterCancel, 8)

        await blocker.releaseAll()
        for task in tasks { _ = await task.result }
    }
}
