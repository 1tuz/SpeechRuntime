import Foundation
import XCTest
@testable import SpeechRuntimeApp

final class RuntimeAPIFinderTests: XCTestCase {
    func testDiarizationUsesExistingPCMBytesWithoutReencoding() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let tokenURL = directory.appendingPathComponent("token")
        try "test-token".write(to: tokenURL, atomically: true, encoding: .utf8)
        let pcm = Data(repeating: 0, count: 32_000)
        var postedBody: Data?
        let api = RuntimeAPI(endpoint: URL(string: "http://127.0.0.1:8477")!, tokenURL: tokenURL) { request in
            if request.url?.path == "/v1/diarization" {
                let body = Data("{\"modes\":{\"nemotron\":{\"available\":true,\"model_available\":true}}}".utf8)
                return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            postedBody = request.httpBody
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Sample-Format"), "s16le")
            let body = Data("{\"turns\":[{\"speaker_id\":\"remote:1\",\"start_ms\":0,\"end_ms\":500}]}".utf8)
            return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let turns = try await api.diarizationTurns(pcmS16le: pcm)
        XCTAssertEqual(postedBody, pcm)
        XCTAssertEqual(turns.map(\.speaker), [1])
    }

    func testBatchRetryReusesExactRequestAndCancellationStopsNextAttempt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FinderAPITests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let tokenURL = directory.appendingPathComponent("token")
        try "test-token".write(to: tokenURL, atomically: true, encoding: .utf8)

        let transport = RetryThenWaitTransport()
        let endpoint = URL(string: "http://127.0.0.1:8477")!
        let api = RuntimeAPI(endpoint: endpoint, tokenURL: tokenURL) { request in
            try await transport.send(request)
        }
        let task = Task { try await api.transcribeBatch(samples: [0.25, -0.5], model: "selected-asr") }

        for _ in 0..<200 {
            if await transport.requests().count == 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation while the bounded retry was pending")
        } catch is CancellationError { }

        let requests = await transport.requests()
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].httpBody, requests[1].httpBody)
        XCTAssertEqual(requests[0].url?.query, "model=selected-asr&priority=batch")
        XCTAssertEqual(requests[1].url?.query, "model=selected-asr&priority=batch")
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "X-Sample-Format"), "f32le")
        XCTAssertEqual(FinderBatchRetryPolicy.delay(statusCode: 503, retryAfter: "0", retriesUsed: 0), 0)
        XCTAssertNil(FinderBatchRetryPolicy.delay(statusCode: 503, retryAfter: "1", retriesUsed: 2))
        XCTAssertNil(FinderBatchRetryPolicy.delay(statusCode: 500, retryAfter: "1", retriesUsed: 0))
        XCTAssertEqual(FinderBatchRetryPolicy.delay(statusCode: 429, retryAfter: "60", retriesUsed: 0), 5)
    }

    func testLoopbackSessionRedirectDelegateRejectsRedirectTarget() {
        let delegate = RejectAllRedirects()
        let session = URLSession.shared
        let source = URL(string: "http://127.0.0.1:8477/v1/audio/transcriptions")!
        let target = URL(string: "https://example.com/collect")!
        let task = session.dataTask(with: source)
        let response = HTTPURLResponse(url: source, statusCode: 307, httpVersion: "HTTP/1.1",
                                       headerFields: ["Location": target.absoluteString])!
        var redirect: URLRequest? = URLRequest(url: target)
        delegate.urlSession(session, task: task, willPerformHTTPRedirection: response,
                            newRequest: URLRequest(url: target)) { redirect = $0 }
        XCTAssertNil(redirect)
        task.cancel()
    }
}

private actor RetryThenWaitTransport {
    private var captured: [URLRequest] = []

    func requests() -> [URLRequest] { captured }

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        captured.append(request)
        if captured.count == 1 {
            return (Data("{\"error\":\"busy\"}".utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: "HTTP/1.1",
                                    headerFields: ["Retry-After": "0"])!)
        }
        try await Task.sleep(nanoseconds: 30_000_000_000)
        return (Data("{\"text\":\"unexpected\"}".utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
    }
}
