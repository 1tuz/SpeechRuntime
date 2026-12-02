import Foundation
import XCTest
@testable import SpeechRuntimeCore

final class ServerConfigurationTests: XCTestCase {
    func testNestedServerPortOverridesLegacyPortAndGigaAMIsOnlyImplicitMigration() {
        let migrated = RuntimeConfig(jsonObject: [
            "port": 8400,
            "server": ["port": 9400, "bindAddress": "127.0.0.1"],
            "models": [
                "parakeet-ultra": ["path": "/models/p.gguf"],
                "gigaam-v4-rnnt": ["path": "/models/g.gguf"],
            ],
        ])
        XCTAssertEqual(migrated.port, 9400)
        XCTAssertEqual(migrated.defaultModel, "gigaam-v4-rnnt")

        let explicit = RuntimeConfig(jsonObject: [
            "models": [
                "parakeet-ultra": ["path": "/models/p.gguf"],
                "gigaam-v4-rnnt": ["path": "/models/g.gguf"],
            ],
            "defaultModel": "parakeet-ultra",
        ])
        XCTAssertEqual(explicit.defaultModel, "parakeet-ultra")
    }

    func testActiveEndpointBuildsSafeWildcardAndIPv6ClientURLs() throws {
        XCTAssertEqual(ActiveServerEndpoint(bindAddress: "0.0.0.0", port: 9001,
                                             basePath: "/speech", processID: 1).url?.absoluteString,
                       "http://127.0.0.1:9001/speech")
        XCTAssertEqual(ActiveServerEndpoint(bindAddress: "::", port: 9002,
                                             basePath: "", processID: 1).url?.absoluteString,
                       "http://[::1]:9002")
    }

    func testExternalHealthAliasCannotBypassBearerAuth() async {
        let config = RuntimeConfig(jsonObject: [
            "server": [
                "bindAddress": "127.example.org", "port": 8477, "basePath": "/api",
                "routes": ["GET /status": "/health"],
            ],
        ])
        let router = Router(token: AuthToken(value: "secret"),
                            worker: WorkerClient(workerPath: "/missing", log: { _ in }),
                            config: { config }, idle: IdlePolicy(), log: { _ in })
        let response = await router.handle(HTTPRequest(method: "GET", path: "/api/status", query: [:],
                                                        headers: [:], body: Data()))
        XCTAssertEqual(response.status, 401)
        XCTAssertFalse(config.bindIsLoopback, "a DNS name beginning with 127. must not be trusted as loopback")

        // The legacy, unprefixed route remains active alongside basePath routes.
        let legacy = await router.handle(HTTPRequest(method: "GET", path: "/v1/models", query: [:],
                                                      headers: [:], body: Data()))
        XCTAssertEqual(legacy.status, 401)
    }

    func testCorsPreflightRequiresAllowedOriginMethodAndHeaders() async {
        let config = RuntimeConfig(jsonObject: [
            "server": ["bindAddress": "127.0.0.1", "cors": ["allowedOrigins": ["https://client.example"]]],
        ])
        let router = Router(token: AuthToken(value: "secret"),
                            worker: WorkerClient(workerPath: "/missing", log: { _ in }),
                            config: { config }, idle: IdlePolicy(), log: { _ in })

        let allowed = await router.handle(HTTPRequest(method: "OPTIONS", path: "/v1/models", query: [:], headers: [
            "origin": "https://client.example",
            "access-control-request-method": "GET",
            "access-control-request-headers": "authorization, content-type",
        ], body: Data()))
        XCTAssertEqual(allowed.status, 200)
        XCTAssertEqual(allowed.headers["Access-Control-Allow-Origin"], "https://client.example")

        let disallowedMethod = await router.handle(HTTPRequest(method: "OPTIONS", path: "/v1/models", query: [:], headers: [
            "origin": "https://client.example", "access-control-request-method": "PUT",
        ], body: Data()))
        XCTAssertEqual(disallowedMethod.status, 403)

        let disallowedOrigin = await router.handle(HTTPRequest(method: "OPTIONS", path: "/v1/models", query: [:], headers: [
            "origin": "https://attacker.example", "access-control-request-method": "GET",
        ], body: Data()))
        XCTAssertEqual(disallowedOrigin.status, 403)

        let disallowedHeader = await router.handle(HTTPRequest(method: "OPTIONS", path: "/v1/models", query: [:], headers: [
            "origin": "https://client.example", "access-control-request-method": "GET",
            "access-control-request-headers": "x-arbitrary-secret",
        ], body: Data()))
        XCTAssertEqual(disallowedHeader.status, 403)
    }

    func testBasePathAndAliasAreCanonicalBeforeUploadBodyLimit() {
        let config = RuntimeConfig(jsonObject: ["server": [
            "basePath": "/api",
            "routes": ["POST /meeting": "/v1/audio/diarization"],
        ]])
        let router = Router(token: AuthToken(value: "secret"),
                            worker: WorkerClient(workerPath: "/missing", log: { _ in }),
                            config: { config }, idle: IdlePolicy(), log: { _ in })
        let raw = Data("POST /api/meeting HTTP/1.1\r\nContent-Length: \(Router.diarizationBodyBytes + 1)\r\n\r\n".utf8)
        let result = HTTPServer.parse(raw, canonicalPath: { method, path in
            router.canonicalPath(method: method, path: path)
        })
        guard case .rejected(let failure) = result else {
            return XCTFail("canonicalized diarization path must apply its smaller cap")
        }
        XCTAssertEqual(failure.status, 413)
    }

    func testCanonicalizationIsAppliedOnceAndPreservesLegacyPrefixOverlap() {
        let config = RuntimeConfig(jsonObject: ["server": [
            "basePath": "/v1",
            "routes": ["GET /status": "/health"],
        ]])
        let router = Router(token: AuthToken(value: "secret"),
                            worker: WorkerClient(workerPath: "/missing", log: { _ in }),
                            config: { config }, idle: IdlePolicy(), log: { _ in })
        XCTAssertEqual(router.canonicalPath(method: "GET", path: "/v1/models"), "/v1/models",
                       "the existing unprefixed endpoint must win over the overlapping base path")
        XCTAssertEqual(router.canonicalPath(method: "GET", path: "/v1/status"), "/health")

        let raw = Data("POST /v1/v1/audio/diarization HTTP/1.1\r\nContent-Length: \(Router.diarizationBodyBytes + 1)\r\n\r\n".utf8)
        let result = HTTPServer.parse(raw, canonicalPath: { method, path in
            router.canonicalPath(method: method, path: path)
        })
        guard case .rejected(let failure) = result else {
            return XCTFail("HTTP framing must normalize the path once before body cap checks")
        }
        XCTAssertEqual(failure.status, 413)
    }

    func testLoadRejectsWrappedOrFractionalPorts() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("config.json")
        for contents in [#"{"server":{"port":65536}}"#, #"{"server":{"port":8477.5}}"#, #"{"port":-1}"#] {
            try Data(contents.utf8).write(to: url)
            XCTAssertThrowsError(try RuntimeConfig.load(at: url), "invalid port must fail: \(contents)")
        }
    }

    func testLoadRejectsAliasChainsAndCanonicalRouteCollisions() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("config.json")
        let configs = [
            #"{"server":{"routes":{"GET /a":"/b","GET /b":"/v1/audio/diarization"}}}"#,
            #"{"server":{"routes":{"GET /v1/models":"/v1/audio/diarization"}}}"#,
        ]
        for contents in configs {
            try Data(contents.utf8).write(to: url)
            XCTAssertThrowsError(try RuntimeConfig.load(at: url), "invalid aliases must fail: \(contents)")
        }
    }

    func testOpenAIProfileMapsJSONRequestAndResponseFieldsOnSupportedRoute() async throws {
        let config = RuntimeConfig(jsonObject: ["server": ["profiles": [
            "openai": ["POST /openai/text/format": [
                "target": "/v1/text/format",
                "requestFields": ["transcript": "text"],
                "responseFields": ["formatted_text": "text"],
            ]],
        ]]])
        let router = Router(token: AuthToken(value: "secret"),
                            worker: WorkerClient(workerPath: "/missing", log: { _ in }),
                            config: { config }, idle: IdlePolicy(), log: { _ in })
        let body = try JSONSerialization.data(withJSONObject: ["transcript": "Kubernetes"])
        let response = await router.handle(HTTPRequest(method: "POST", path: "/openai/text/format", query: [:],
                                                        headers: ["authorization": "Bearer secret",
                                                                  "content-type": "application/json"], body: body))
        XCTAssertEqual(response.status, 200)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        XCTAssertEqual(object["raw_text"] as? String, "Kubernetes")
        XCTAssertEqual(object["text"] as? String, "Kubernetes")
        XCTAssertNil(object["formatted_text"])
    }
}
