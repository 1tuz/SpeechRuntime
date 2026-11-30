import Foundation
import SpeechTextTools
import XCTest
@testable import SpeechRuntimeCore

/// No worker, audio fixtures, model assets, or listening HTTP socket are needed.
final class TextNormalizationAPITests: XCTestCase {
    private func request(_ body: [String: Any], path: String = "/v1/text/normalize",
                         authorized: Bool = true) throws -> HTTPRequest {
        HTTPRequest(method: "POST", path: path, query: [:],
                    headers: authorized ? ["authorization": "Bearer test-token"] : [:],
                    body: try JSONSerialization.data(withJSONObject: body))
    }

    private func router(_ store: DictionaryStore) -> Router {
        Router(token: AuthToken(value: "test-token"),
               worker: WorkerClient(workerPath: "/nonexistent/sr-worker") { _ in },
               config: { RuntimeConfig(jsonObject: [:]) }, idle: IdlePolicy(),
               dictionaryStore: store, log: { _ in })
    }

    @MainActor
    func testOptInProfileAndLegacyCompatibility() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictionaryStore(url: directory.appendingPathComponent("dictionary.json"))
        _ = try await store.save(.init(entries: [
            .init(id: "helm", canonical: "Helm", aliases: ["хельм"], profile: "devops"),
        ]), expected: nil)
        let sut = router(store)
        let response = await sut.handle(try request(["text": "Не удаляй Хельм", "profiles": ["devops"]]))
        XCTAssertEqual(response.status, 200)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        XCTAssertEqual(object["raw_text"] as? String, "Не удаляй Хельм")
        XCTAssertEqual(object["text"] as? String, "Не удаляй Helm")
        XCTAssertEqual((object["dictionary_etag"] as? String)?.count, 64)
        let disabled = await sut.handle(try request(["text": "Хельм", "profiles": []]))
        let disabledJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: disabled.body) as? [String: Any])
        XCTAssertEqual(disabledJSON["text"] as? String, "Хельм")
        let legacy = await sut.handle(try request(["text": "Хельм"], path: "/v1/text/postprocess"))
        let legacyJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: legacy.body) as? [String: Any])
        XCTAssertEqual(Set(legacyJSON.keys), ["text"])
        XCTAssertEqual(legacyJSON["text"] as? String, "Хельм")
    }

    @MainActor
    func testAuthorizationAndStrictRequestTypes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sut = router(DictionaryStore(url: directory.appendingPathComponent("dictionary.json")))
        let unauthorized = await sut.handle(try request(["text": "Хельм", "profiles": []], authorized: false))
        XCTAssertEqual(unauthorized.status, 401)
        let wrongType = await sut.handle(try request(["text": "Хельм", "profiles": [], "cleanup": "yes"]))
        XCTAssertEqual(wrongType.status, 400)
        let implicitProfile = await sut.handle(try request(["text": "Хельм"]))
        XCTAssertEqual(implicitProfile.status, 400)
        XCTAssertEqual(Router.bodyLimit(for: "POST", path: "/v1/text/normalize"), 1_048_576)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }
}
