import Foundation
import XCTest
@testable import SpeechRuntimeCore

/// API tests for the explicit forced-alignment endpoint (`POST /v1/audio/align`).
/// Every guard runs before any worker IPC, so the failure modes are exercised
/// with a non-existent worker path; the success path runs the real worker
/// binary and a GGUF pointed at by `SR_TEST_ALIGN_MODEL` when both are
/// available and is skipped otherwise, exactly like the Smart Turn fixture test.
final class AlignAPITests: XCTestCase {
    private var workDir: URL!

    override func setUp() {
        workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("align-api-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: workDir)
    }

    private func makeRouter(workerPath: String = "/nonexistent/sr-worker", spec: [String: Any] = ["models": [:]]) -> Router {
        let snapshot = RuntimeConfig(jsonObject: spec)
        return Router(
            token: AuthToken(value: "test-token"),
            worker: WorkerClient(workerPath: workerPath) { _ in },
            config: { snapshot },
            idle: IdlePolicy(),
            voices: VoiceStore(),
            log: { _ in }
        )
    }

    private func request(
        _ method: String, _ path: String, body: Any? = nil,
        token: String = "test-token", rawBody: Data? = nil, contentType: String? = nil
    ) -> HTTPRequest {
        var headers = ["authorization": "Bearer \(token)"]
        // The align route selects the base64 field by Content-Type, so JSON bodies must say so.
        if let contentType {
            headers["content-type"] = contentType
        } else if body != nil, rawBody == nil {
            headers["content-type"] = "application/json"
        }
        return HTTPRequest(
            method: method, path: path, query: [:], headers: headers,
            body: rawBody ?? body.flatMap { try? JSONSerialization.data(withJSONObject: $0) } ?? Data())
    }

    private func text(_ response: HTTPResponse) -> String {
        String(data: response.body, encoding: .utf8) ?? ""
    }

    private func json(_ response: HTTPResponse) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    }

    /// Canonical 44-byte RIFF/WAVE header around 16-bit mono PCM.
    private func wav(rate: UInt32, pcm: [Int16]) -> Data {
        var wav = Data()
        let dataBytes = pcm.count * 2
        let total = 36 + dataBytes
        func append(_ s: String) { wav.append(contentsOf: Array(s.utf8)) }
        func appendU16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        func appendU32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        append("RIFF"); appendU32(UInt32(total)); append("WAVE")
        append("fmt "); appendU32(16); appendU16(1); appendU16(1)
        appendU32(rate); appendU32(rate * 2); appendU16(2); appendU16(16)
        append("data"); appendU32(UInt32(dataBytes))
        for sample in pcm { withUnsafeBytes(of: sample.littleEndian) { wav.append(contentsOf: $0) } }
        return wav
    }

    /// Raw 16-bit little-endian mono samples, the `sample_format: "s16le"` form.
    private func s16le(_ pcm: [Int16]) -> Data {
        var data = Data(capacity: pcm.count * 2)
        for sample in pcm { withUnsafeBytes(of: sample.littleEndian) { data.append(contentsOf: $0) } }
        return data
    }

    private func alignBody(model: String? = nil, text: String? = "привет", audioBase64: String? = nil,
                           sampleFormat: String? = nil) -> [String: Any] {
        var body: [String: Any] = [:]
        if let model { body["model"] = model }
        if let text { body["text"] = text }
        if let audioBase64 { body["audio_base64"] = audioBase64 }
        if let sampleFormat { body["sample_format"] = sampleFormat }
        return body
    }

    // MARK: - Auth

    func testAlignRouteRequiresBearerToken() async {
        let router = makeRouter()
        let response = await router.handle(request("POST", "/v1/audio/align", token: ""))
        XCTAssertEqual(response.status, 401, "alignment must not answer without a token")
    }

    // MARK: - Explicit-model invariant

    func testAlignRejectsUnknownModelInsteadOfFallingBack() async throws {
        let router = makeRouter()
        let response = await router.handle(
            request("POST", "/v1/audio/align", body: alignBody(model: "whisper-align")))
        XCTAssertEqual(response.status, 400)
        XCTAssertTrue(text(response).contains("unknown alignment model"), text(response))
    }

    // MARK: - Transcript guards

    func testAlignRequiresNonEmptyText() async throws {
        let router = makeRouter()
        for body in [alignBody(text: nil), alignBody(text: "   ")] {
            let response = await router.handle(request("POST", "/v1/audio/align", body: body))
            XCTAssertEqual(response.status, 400)
            let error = try XCTUnwrap(try json(response)["error"] as? String)
            XCTAssertEqual(error, "field \"text\" is required", error)
        }
    }

    func testAlignRejectsTextOver4000Characters() async throws {
        let router = makeRouter()
        let response = await router.handle(
            request("POST", "/v1/audio/align", body: alignBody(text: String(repeating: "а", count: 4001))))
        XCTAssertEqual(response.status, 400)
        XCTAssertTrue(text(response).contains("text is longer than 4000 characters"), text(response))
    }

    // MARK: - Audio guards

    func testAlignNormalizesNon16kHzAudioBeforeWorker() async throws {
        let router = makeRouter()
        let audio = wav(rate: 48_000, pcm: [Int16](repeating: 0, count: 480))
        let response = await router.handle(request(
            "POST", "/v1/audio/align",
            body: alignBody(audioBase64: audio.base64EncodedString())))
        XCTAssertEqual(response.status, 400)
        XCTAssertFalse(text(response).contains("send 16000 Hz"), text(response))
    }

    func testAlignRejectsEmptyAudio() async throws {
        let router = makeRouter()
        let response = await router.handle(request(
            "POST", "/v1/audio/align", body: alignBody(audioBase64: "", sampleFormat: "s16le")))
        XCTAssertEqual(response.status, 400)
        XCTAssertTrue(text(response).contains("empty audio"), text(response))
    }

    func testAlignRejectsAudioOver25Seconds() async throws {
        let router = makeRouter()
        // 401_000 samples = 25_062 ms: just past the cap.
        let audio = s16le([Int16](repeating: 0, count: 401_000))
        let response = await router.handle(request(
            "POST", "/v1/audio/align",
            body: alignBody(audioBase64: audio.base64EncodedString(), sampleFormat: "s16le")))
        XCTAssertEqual(response.status, 400)
        XCTAssertTrue(text(response).contains("at most 25000 ms"), text(response))
    }

    // MARK: - Missing asset

    func testAlignReportsAMissingModelAssetExplicitly() async throws {
        try XCTSkipIf(FileManager.default.fileExists(atPath: Paths.alignmentModel.path),
                      "the pinned asset is installed on this machine; the missing-asset path is not reachable")
        let router = makeRouter()
        let audio = wav(rate: 16_000, pcm: [Int16](repeating: 0, count: 1600))
        let response = await router.handle(request(
            "POST", "/v1/audio/align", body: alignBody(audioBase64: audio.base64EncodedString())))
        XCTAssertEqual(response.status, 400)
        XCTAssertTrue(text(response).contains("not installed"), text(response))
    }

    // MARK: - Body cap at parse time

    func testParseRejectsDeclaredBodyOverTheAlignCap() {
        let raw = Data("POST /v1/audio/align HTTP/1.1\r\nContent-Length: \(Router.alignBodyBytes + 1)\r\n\r\n".utf8)
        guard case .rejected(let failure) = HTTPServer.parse(raw) else {
            return XCTFail("expected rejection")
        }
        XCTAssertEqual(failure, .bodyTooLarge)
        XCTAssertEqual(failure.status, 413)
    }

    // MARK: - Success path over the real worker

    /// Integration guard: the real worker loads the GGUF at `SR_TEST_ALIGN_MODEL`
    /// and answers with the documented fields. Skipped unless that env var points
    /// at an existing file and a debug worker binary is present.
    func testAlignEndToEndWithRealWorkerAndConfiguredModel() async throws {
        guard let modelPath = ProcessInfo.processInfo.environment["SR_TEST_ALIGN_MODEL"],
              FileManager.default.fileExists(atPath: modelPath) else {
            throw XCTSkip("set SR_TEST_ALIGN_MODEL to an existing GGUF to run this")
        }
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // SpeechRuntimeCoreTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // daemon
            .deletingLastPathComponent()  // runtime
        let binary = ["worker/target/debug/sr-worker", "worker/target/release/sr-worker"]
            .map { repoRoot.appendingPathComponent($0).path }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let binary else { throw XCTSkip("needs a built worker binary") }
        let router = makeRouter(workerPath: binary, spec: [
            "models": [:],
            "alignment": ["model": modelPath, "backend": "gpu"],
        ])
        try await router.worker.start()
        defer { Task { await router.worker.stop() } }

        let halfSecond = [Int16](repeating: 0, count: 8_000)
        let response = await router.handle(request(
            "POST", "/v1/audio/align",
            body: alignBody(audioBase64: wav(rate: 16_000, pcm: halfSecond).base64EncodedString())))
        XCTAssertEqual(response.status, 200, text(response))
        let payload = try json(response)
        XCTAssertEqual(payload["model"] as? String, "gigaam-multilingual-ctc")
        let words = try XCTUnwrap(payload["words"] as? [[String: Any]])
        XCTAssertEqual(words.count, 1, "0.5 s of silence aligned to \"привет\" must yield one word")
        XCTAssertEqual(words.first?["word"] as? String, "привет")
        XCTAssertEqual(payload["audio_ms"] as? Int, 500)
        XCTAssertEqual(payload["resolution_ms"] as? Int, 40)
        XCTAssertNotNil(payload["inference_ms"])
        XCTAssertNotNil(payload["queue_ms"])
        XCTAssertNotNil(payload["wall_ms"])
    }
}
