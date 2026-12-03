import Foundation
import SpeechTextTools
import XCTest
@testable import SpeechRuntimeCore

/// The maintenance drain contract: `POST /v1/maintenance/drain` arms an absolute-deadline
/// window, work-creating routes answer 503 with `Retry-After: 30` while it is active,
/// `/health` reports the effective state top-level, and the window expires on its own.
final class MaintenanceDrainTests: XCTestCase {
    private let tokenHeader = ["authorization": "Bearer test-token"]

    private func makeRouter(store: DictionaryStore = DictionaryStore(
        url: FileManager.default.temporaryDirectory
            .appendingPathComponent("drain-dict-\(UUID().uuidString).json")
    )) throws -> Router {
        let json = #"{"models":{"alpha":{"path":"/tmp/a.gguf"}}}"#
        let object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        return Router(
            token: AuthToken(value: "test-token"),
            worker: WorkerClient(workerPath: "/nonexistent/sr-worker") { _ in },
            config: { RuntimeConfig(jsonObject: object) },
            idle: IdlePolicy(), tts: TtsHost(binaryPath: "", log: { _ in }),
            voices: VoiceStore(), dictionaryStore: store, log: { _ in })
    }

    private func request(_ method: String, _ path: String, body: Data = Data()) -> HTTPRequest {
        HTTPRequest(method: method, path: path, query: [:], headers: tokenHeader, body: body)
    }

    private func jsonPayload(_ response: HTTPResponse) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    }

    // MARK: - Route and /health

    func testHealthReportsDrainingOnlyWhileArmed() async throws {
        let router = try makeRouter()
        var health = try jsonPayload(await router.handle(request("GET", "/health")))
        XCTAssertEqual(health["draining"] as? Bool, false)
        let arm = try jsonPayload(await router.handle(request(
            "POST", "/v1/maintenance/drain",
            body: Data(#"{"draining": true, "ttl_seconds": 60}"#.utf8))))
        XCTAssertEqual(arm["ok"] as? Bool, true)
        XCTAssertEqual(arm["draining"] as? Bool, true)
        health = try jsonPayload(await router.handle(request("GET", "/health")))
        XCTAssertEqual(health["draining"] as? Bool, true)
        let clear = try jsonPayload(await router.handle(request(
            "POST", "/v1/maintenance/drain", body: Data(#"{"draining": false}"#.utf8))))
        XCTAssertEqual(clear["ok"] as? Bool, true)
        XCTAssertEqual(clear["draining"] as? Bool, false)
        health = try jsonPayload(await router.handle(request("GET", "/health")))
        XCTAssertEqual(health["draining"] as? Bool, false)
    }

    func testWorkRoutesAnswer503WithRetryAfterWhileDrainingAndRecover() async throws {
        let router = try makeRouter()
        _ = await router.handle(request(
            "POST", "/v1/maintenance/drain", body: Data(#"{"draining": true}"#.utf8)))
        let gated: [(method: String, path: String, body: Data)] = [
            ("POST", "/v1/streams", Data(#"{"model":"alpha"}"#.utf8)),
            ("POST", "/v1/audio/transcriptions", Data()),
            ("POST", "/v1/models/load", Data(#"{"model":"alpha"}"#.utf8)),
            // Select also performs a model load, so it sits behind the same gate.
            ("POST", "/v1/models/select", Data(#"{"model":"alpha"}"#.utf8)),
            // TTS load/synthesize own the sidecar model and multi-second jobs that
            // would be killed mid-flight; turn/diarization may lazily load models.
            ("POST", "/v1/tts/models/load", Data(#"{"model":"alpha"}"#.utf8)),
            ("POST", "/v1/tts/synthesize", Data(#"{}"#.utf8)),
            ("POST", "/v1/audio/diarization", Data(#"{}"#.utf8)),
            ("POST", "/v1/audio/turn", Data()),
        ]
        for route in gated {
            let response = await router.handle(request(route.method, route.path, body: route.body))
            XCTAssertEqual(response.status, 503, route.path)
            XCTAssertEqual(response.headers["Retry-After"], "30", route.path)
            let payload = try jsonPayload(response)
            XCTAssertNotNil(payload["error"] as? String, "\(route.path) must use the error envelope")
        }
        _ = await router.handle(request(
            "POST", "/v1/maintenance/drain", body: Data(#"{"draining": false}"#.utf8)))
        for route in gated {
            let response = await router.handle(request(route.method, route.path, body: route.body))
            XCTAssertNotEqual(response.status, 503, "\(route.path) must recover after the clear")
            XCTAssertEqual(response.status, 400, "\(route.path) fails on the absent worker, not the drain")
        }
    }

    func testReadRoutesStayAvailableWhileDraining() async throws {
        let router = try makeRouter()
        _ = await router.handle(request(
            "POST", "/v1/maintenance/drain", body: Data(#"{"draining": true}"#.utf8)))
        let health = await router.handle(request("GET", "/health"))
        XCTAssertEqual(health.status, 200)
        let models = await router.handle(request("GET", "/v1/models"))
        XCTAssertEqual(models.status, 200)
        let normalize = await router.handle(request(
            "POST", "/v1/text/normalize", body: Data(#"{"text":"не удаляй kubernetes"}"#.utf8)))
        XCTAssertEqual(normalize.status, 200)
        // TTS teardown, voice management and cancel stay reachable: they free
        // resources instead of creating work.
        let voices = await router.handle(request("GET", "/v1/tts/voices"))
        XCTAssertEqual(voices.status, 200)
        let unload = await router.handle(request(
            "POST", "/v1/tts/models/unload", body: Data(#"{"model":"alpha"}"#.utf8)))
        XCTAssertNotEqual(unload.status, 503)
        let cancel = await router.handle(request(
            "POST", "/v1/tts/cancel", body: Data(#"{"requestId":"r"}"#.utf8)))
        XCTAssertNotEqual(cancel.status, 503)
    }

    func testDrainRouteRejectsInvalidBodies() async throws {
        let router = try makeRouter()
        let invalidBodies: [String] = [
            "",
            "not json",
            "[]",
            #"{"ttl_seconds": 30}"#,
            #"{"draining": "yes"}"#,
            #"{"draining": true, "ttl_seconds": "soon"}"#,
            #"{"draining": true, "ttl_seconds": true}"#,
        ]
        for body in invalidBodies {
            let response = await router.handle(request(
                "POST", "/v1/maintenance/drain", body: Data(body.utf8)))
            XCTAssertEqual(response.status, 400, "body \(body)")
            let payload = try jsonPayload(response)
            XCTAssertNotNil(payload["error"], "body \(body) must use the error envelope")
        }
        let health = try jsonPayload(await router.handle(request("GET", "/health")))
        XCTAssertEqual(health["draining"] as? Bool, false, "invalid bodies must not arm the window")
    }

    /// One bounded real-time check of the wired expiry path: ttl 1 s, then the
    /// window must clear itself without an explicit clear.
    func testDrainWindowExpiresAfterOneSecondTTL() async throws {
        let router = try makeRouter()
        _ = await router.handle(request(
            "POST", "/v1/maintenance/drain", body: Data(#"{"draining": true, "ttl_seconds": 1}"#.utf8)))
        var health = try jsonPayload(await router.handle(request("GET", "/health")))
        XCTAssertEqual(health["draining"] as? Bool, true)
        let gated = await router.handle(request(
            "POST", "/v1/models/load", body: Data(#"{"model":"alpha"}"#.utf8)))
        XCTAssertEqual(gated.status, 503)
        try await Task.sleep(nanoseconds: 1_150_000_000)
        health = try jsonPayload(await router.handle(request("GET", "/health")))
        XCTAssertEqual(health["draining"] as? Bool, false, "the absolute deadline must clear the window")
        let recovered = await router.handle(request(
            "POST", "/v1/models/load", body: Data(#"{"model":"alpha"}"#.utf8)))
        XCTAssertNotEqual(recovered.status, 503)
    }

    // MARK: - DrainGate (deadline arithmetic, no sleeping)

    func testDrainGateClampsTTLAndExpiresWithoutSleeping() async throws {
        let gate = DrainGate()
        let now = ContinuousClock.now
        // XCTest assert autoclosures are synchronous: read the actor first,
        // then assert on the local. (An `XCTAssert(await ...)` does not compile.)
        var draining = false
        // Floor: 0 and negative values clamp to 1 s.
        _ = await gate.set(true, ttlSeconds: 0, now: now)
        draining = await gate.isDraining(now: now)
        XCTAssertTrue(draining)
        draining = await gate.isDraining(now: now.advanced(by: .seconds(1)))
        XCTAssertFalse(draining)
        _ = await gate.set(true, ttlSeconds: -5, now: now)
        draining = await gate.isDraining(now: now)
        XCTAssertTrue(draining)
        draining = await gate.isDraining(now: now.advanced(by: .seconds(1)))
        XCTAssertFalse(draining)
        // Ceiling: 99_999 clamps to 600 s.
        _ = await gate.set(true, ttlSeconds: 99_999, now: now)
        draining = await gate.isDraining(now: now.advanced(by: .seconds(599)))
        XCTAssertTrue(draining)
        draining = await gate.isDraining(now: now.advanced(by: .seconds(600)))
        XCTAssertFalse(draining)
        // Absent ttl: the 120 s default.
        _ = await gate.set(true, ttlSeconds: nil, now: now)
        draining = await gate.isDraining(now: now.advanced(by: .seconds(119)))
        XCTAssertTrue(draining)
        draining = await gate.isDraining(now: now.advanced(by: .seconds(120)))
        XCTAssertFalse(draining)
        // Expiry cleared the state, so the flag cannot stick forever.
        draining = await gate.isDraining(now: now)
        XCTAssertFalse(draining)
        // Clearing is immediate even with a long window armed.
        _ = await gate.set(true, ttlSeconds: 600, now: now)
        draining = await gate.isDraining(now: now)
        XCTAssertTrue(draining)
        _ = await gate.set(false, ttlSeconds: nil, now: now)
        draining = await gate.isDraining(now: now)
        XCTAssertFalse(draining)
    }
}
