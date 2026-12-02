import Foundation
import XCTest
@testable import SpeechRuntimeCore

final class RemovedEnhancementAPITests: XCTestCase {
    func testFormerLocalVQERoutesReturnGone() async throws {
        let router = Router(
            token: AuthToken(value: "test"),
            worker: WorkerClient(workerPath: "/missing", log: { _ in }),
            config: { RuntimeConfig(jsonObject: ["models": [:]]) },
            idle: IdlePolicy(), log: { _ in }
        )
        let paths: [(String, String)] = [
            ("POST", "/v1/audio/enhance"),
            ("POST", "/v1/enhance/streams"),
            ("POST", "/v1/enhance/streams/audio"),
            ("POST", "/v1/enhance/streams/end"),
            ("DELETE", "/v1/enhance/streams"),
        ]
        for (method, path) in paths {
            let response = await router.handle(HTTPRequest(method: method, path: path, query: [:],
                                                            headers: ["authorization": "Bearer test"], body: Data()))
            XCTAssertEqual(response.status, 410, "\(method) \(path)")
        }

        let unloadBody = try JSONSerialization.data(withJSONObject: ["model": "local-vqe"])
        let unload = await router.handle(HTTPRequest(method: "POST", path: "/v1/models/unload", query: [:],
                                                     headers: ["authorization": "Bearer test"], body: unloadBody))
        XCTAssertEqual(unload.status, 410)
    }
}
