import Foundation
import XCTest
@testable import SpeechRuntimeCore

/// API tests for the explicit Smart Turn endpoints (`POST /v1/audio/turn`,
/// `GET /v1/audio/features`). Every guard runs before any worker IPC, so the
/// failure modes are exercised with a non-existent worker path; the success
/// path runs the real worker binary and the pinned model when both are
/// installed and is skipped otherwise, exactly like the Rust fixture test.
final class TurnAPITests: XCTestCase {
    private var workDir: URL!

    override func setUp() {
        workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("turn-api-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: workDir)
    }

    private func makeRouter(workerPath: String = "/nonexistent/sr-worker") -> Router {
        let spec: [String: Any] = ["models": [:]]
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
        _ method: String, _ path: String, body: Data = Data(),
        format: String? = nil, token: String = "test-token"
    ) -> HTTPRequest {
        var headers = ["authorization": "Bearer \(token)"]
        if let format { headers["x-sample-format"] = format }
        return HTTPRequest(method: method, path: path, query: [:], headers: headers, body: body)
    }

    private func text(_ response: HTTPResponse) -> String {
        String(data: response.body, encoding: .utf8) ?? ""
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

    // MARK: - Auth

    func testTurnRoutesRequireBearerToken() async {
        let router = makeRouter()
        let turn = await router.handle(request("POST", "/v1/audio/turn", token: ""))
        XCTAssertEqual(turn.status, 401, "turn must not answer without a token")
        let features = await router.handle(request("GET", "/v1/audio/features", token: ""))
        XCTAssertEqual(features.status, 401, "features must not answer without a token")
    }

    // MARK: - Explicit-model invariant

    func testTurnRejectsUnknownModelInsteadOfFallingBack() async throws {
        let router = makeRouter()
        // The query defaults to smart-turn; anything else must fail loudly.
        let unknown = HTTPRequest(
            method: "POST", path: "/v1/audio/turn", query: ["model": "whisper-turn"],
            headers: ["authorization": "Bearer test-token"],
            body: wav(rate: 16_000, pcm: [0]))
        let fallback = await router.handle(unknown)
        XCTAssertEqual(fallback.status, 400)
        XCTAssertTrue(text(fallback).contains("unknown turn model"), text(fallback))
    }

    func testTurnReportsAMissingModelAssetExplicitly() async throws {
        try XCTSkipIf(FileManager.default.fileExists(atPath: Paths.smartTurnModel.path),
                      "the pinned asset is installed on this machine; the missing-asset path is not reachable")
        let router = makeRouter()
        let response = await router.handle(request("POST", "/v1/audio/turn", body: wav(rate: 16_000, pcm: [0])))
        XCTAssertEqual(response.status, 400)
        XCTAssertTrue(text(response).contains("not installed"), text(response))
    }

    // MARK: - Audio guards

    /// The Router checks the asset before the audio, so these paths are only
    /// reachable on a machine where the pinned asset is installed.
    func testTurnNormalizesNon16kHzAudioBeforeWorker() async throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: Paths.smartTurnModel.path),
                          "needs the installed pinned asset; CI sees the not-installed error first")
        let router = makeRouter()
        let response = await router.handle(request("POST", "/v1/audio/turn", body: wav(rate: 48_000, pcm: [Int16](repeating: 0, count: 48))))
        XCTAssertEqual(response.status, 400)
        XCTAssertFalse(text(response).contains("send 16000 Hz"), text(response))
    }

    func testTurnRejectsEmptyRawAudio() async throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: Paths.smartTurnModel.path),
                          "needs the installed pinned asset; CI sees the not-installed error first")
        let router = makeRouter()
        let response = await router.handle(request("POST", "/v1/audio/turn", body: Data(), format: "s16le"))
        XCTAssertEqual(response.status, 400)
        XCTAssertTrue(text(response).contains("empty audio"), text(response))
    }

    // MARK: - Features listing

    func testFeaturesMirrorTheInstalledAsset() async throws {
        let router = makeRouter()
        let features = await router.handle(request("GET", "/v1/audio/features"))
        XCTAssertEqual(features.status, 200)
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: features.body) as? [String: Any])
        let detection = try XCTUnwrap(payload["turn_detection"] as? [String: Any])
        XCTAssertEqual(detection["model"] as? String, "smart-turn-v3.2")
        XCTAssertEqual(detection["window_ms"] as? Int, 8000)
        XCTAssertEqual(detection["available"] as? Bool,
                       FileManager.default.fileExists(atPath: Paths.smartTurnModel.path),
                       "availability must come from the asset, not a constant")
    }

    // MARK: - Success path over the real worker

    /// Integration guard: the real worker loads the pinned asset and answers
    /// with the documented fields. Skipped when either is missing (CI without
    /// optional assets, or a source-only checkout without a debug build).
    func testTurnEndToEndWithRealWorkerAndPinnedModel() async throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // SpeechRuntimeCoreTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // daemon
            .deletingLastPathComponent()  // runtime
        let binary = ["worker/target/debug/sr-worker", "worker/target/release/sr-worker"]
            .map { repoRoot.appendingPathComponent($0).path }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
        let model = Paths.smartTurnModel.path
        guard let binary, FileManager.default.fileExists(atPath: model) else {
            throw XCTSkip("needs a built worker binary and the installed pinned model")
        }
        let router = makeRouter(workerPath: binary)
        try await router.worker.start()
        defer { Task { await router.worker.stop() } }

        let secondOfSilence = [Int16](repeating: 0, count: 16_000)
        let response = await router.handle(request("POST", "/v1/audio/turn", body: wav(rate: 16_000, pcm: secondOfSilence)))
        XCTAssertEqual(response.status, 200, text(response))
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        let probability = try XCTUnwrap(payload["probability"] as? Double)
        XCTAssertTrue((0.0...1.0).contains(probability), "probability \(probability) outside [0, 1]")
        XCTAssertNotNil(payload["is_turn_complete"])
        XCTAssertEqual(payload["model"] as? String, "smart-turn")
        XCTAssertEqual(payload["audio_ms"] as? Int, 1000)
        XCTAssertEqual((payload["inference_ms"] as? Double ?? 0) > 0, true, "inference_ms must be reported")
        XCTAssertEqual((payload["wall_ms"] as? Int ?? 0) >= 0, true, "wall_ms must be reported")
    }
}
