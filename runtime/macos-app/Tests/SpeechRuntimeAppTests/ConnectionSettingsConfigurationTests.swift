import XCTest
@testable import SpeechRuntimeApp

final class ConnectionSettingsConfigurationTests: XCTestCase {
    func testRunningServiceStoresValidatedSettingsAsPendingWithoutChangingEffectiveConfig() throws {
        let original: [String: Any] = [
            "port": 8477,
            "models": ["gigaam-v4-rnnt": ["path": "/models/gigaam.gguf"]],
            "server": [
                "bindAddress": "127.0.0.1",
                "port": 8477,
                "basePath": "",
                "cors": ["allowedOrigins": []],
                "routes": [:],
                "futureOption": "keep",
            ],
        ]

        let updated = try ConnectionSettingsConfiguration.updating(
            original,
            bindAddress: "::1",
            port: 9543,
            basePath: "/speech",
            corsAllowedOrigins: ["https://client.example"],
            routeAliases: ["GET /status": "/health"],
            deferUntilNextStart: true
        )

        let effective = try XCTUnwrap(updated["server"] as? [String: Any])
        let pending = try XCTUnwrap(updated["pendingServer"] as? [String: Any])
        XCTAssertEqual((effective["port"] as? NSNumber)?.intValue, 8477)
        XCTAssertEqual((pending["port"] as? NSNumber)?.intValue, 9543)
        XCTAssertEqual((updated["port"] as? NSNumber)?.intValue, 8477)
        XCTAssertEqual((effective["futureOption"] as? String), "keep")
        XCTAssertEqual((pending["futureOption"] as? String), "keep")
        XCTAssertNotNil(updated["models"])

        let updatedAgain = try ConnectionSettingsConfiguration.updating(
            updated,
            bindAddress: "::1",
            port: 9555,
            basePath: "/speech",
            corsAllowedOrigins: ["https://client.example"],
            routeAliases: ["GET /status": "/health"],
            deferUntilNextStart: true
        )
        let pendingAgain = try XCTUnwrap(updatedAgain["pendingServer"] as? [String: Any])
        XCTAssertEqual((pendingAgain["futureOption"] as? String), "keep")
        XCTAssertEqual((pendingAgain["port"] as? NSNumber)?.intValue, 9555)
    }

    func testPromotionAppliesPendingSettingsAndPreservesModelConfig() throws {
        let original = try ConnectionSettingsConfiguration.updating(
            ["port": 8477, "models": ["model": ["path": "/models/model.gguf"]],
             "server": ["bindAddress": "127.0.0.1", "port": 8477]],
            bindAddress: "0.0.0.0",
            port: 9543,
            basePath: "/speech",
            corsAllowedOrigins: [],
            routeAliases: ["GET /status": "/health"],
            deferUntilNextStart: true
        )

        let promoted = try ConnectionSettingsConfiguration.promotingPending(original)
        let active = try XCTUnwrap(promoted["server"] as? [String: Any])
        XCTAssertEqual(active["bindAddress"] as? String, "0.0.0.0")
        XCTAssertEqual((active["port"] as? NSNumber)?.intValue, 9543)
        XCTAssertEqual((promoted["port"] as? NSNumber)?.intValue, 9543)
        XCTAssertNil(promoted["pendingServer"])
        XCTAssertNotNil(promoted["models"])
    }

    func testInvalidRouteIsRejectedBeforeReturningReplacementConfig() {
        let original: [String: Any] = [
            "port": 8477,
            "models": ["model": ["path": "/models/model.gguf"]],
            "server": ["bindAddress": "127.0.0.1", "port": 8477],
        ]

        XCTAssertThrowsError(try ConnectionSettingsConfiguration.updating(
            original,
            bindAddress: "127.0.0.1",
            port: 8477,
            basePath: "",
            corsAllowedOrigins: [],
            routeAliases: ["GET /status": "/not-a-runtime-route"],
            deferUntilNextStart: false
        ))
        XCTAssertNil(original["pendingServer"])
        XCTAssertEqual((original["port"] as? NSNumber)?.intValue, 8477)
        XCTAssertNotNil(original["models"])
    }

    func testStoppedServiceUpdatesActiveSettingsAndClearsOldPendingSettings() throws {
        let original: [String: Any] = [
            "port": 8477,
            "pendingServer": ["bindAddress": "0.0.0.0", "port": 9999],
        ]

        let updated = try ConnectionSettingsConfiguration.updating(
            original,
            bindAddress: "127.0.0.1",
            port: 8488,
            basePath: "",
            corsAllowedOrigins: [],
            routeAliases: [:],
            deferUntilNextStart: false
        )
        let active = try XCTUnwrap(updated["server"] as? [String: Any])
        XCTAssertEqual((active["port"] as? NSNumber)?.intValue, 8488)
        XCTAssertEqual((updated["port"] as? NSNumber)?.intValue, 8488)
        XCTAssertNil(updated["pendingServer"])
    }
}
