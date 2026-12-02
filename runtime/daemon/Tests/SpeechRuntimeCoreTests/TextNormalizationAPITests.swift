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
    func testGlobalNormalizationAndLegacyPostprocessCompatibility() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictionaryStore(url: directory.appendingPathComponent("dictionary.json"))
        _ = try await store.save(.init(entries: [
            .init(id: "helm", canonical: "Helm", aliases: ["хельм"]),
        ]), expected: nil)
        let sut = router(store)
        let response = await sut.handle(try request(["text": "Не удаляй Хельм"]))
        XCTAssertEqual(response.status, 200)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        XCTAssertEqual(object["raw_text"] as? String, "Не удаляй Хельм")
        XCTAssertEqual(object["text"] as? String, "Не удаляй Helm")
        XCTAssertEqual((object["dictionary_etag"] as? String)?.count, 64)
        let obsolete = await sut.handle(try request(["text": "Хельм", "profiles": []]))
        XCTAssertEqual(obsolete.status, 400)
        let obsoleteJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: obsolete.body) as? [String: Any])
        XCTAssertTrue((obsoleteJSON["error"] as? String)?.contains("profiles are no longer supported") == true)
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
        let unauthorized = await sut.handle(try request(["text": "Хельм"], authorized: false))
        XCTAssertEqual(unauthorized.status, 401)
        let wrongType = await sut.handle(try request(["text": "Хельм", "cleanup": "yes"]))
        XCTAssertEqual(wrongType.status, 400)
        let noDictionary = await sut.handle(try request(["text": "Хельм"]))
        XCTAssertEqual(noDictionary.status, 200)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("dictionary.json").path))
        XCTAssertEqual(Router.bodyLimit(for: "POST", path: "/v1/text/normalize"), 1_048_576)
    }

    @MainActor
    func testFormatEndpointPreservesRawTextAndOptInDictionaryOutput() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictionaryStore(url: directory.appendingPathComponent("dictionary.json"))
        _ = try await store.save(.init(entries: [
            .init(id: "helm", canonical: "Helm", aliases: ["хельм"]),
        ]), expected: nil)
        let sut = router(store)
        let raw = "Хельм ждёт"
        let response = await sut.handle(try request([
            "text": raw,
            "segments": [["raw_text": "Хельм", "source": "mic", "stream_id": "s1"],
                          ["raw_text": "ждёт", "source": "mic", "stream_id": "s1"]],
            "apply_dictionary": true,
        ], path: "/v1/text/format"))
        XCTAssertEqual(response.status, 200)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        XCTAssertEqual(object["raw_text"] as? String, raw)
        XCTAssertEqual(object["formatted_text"] as? String, "Helm ждёт")
        XCTAssertNotNil(object["segments"] as? [[String: Any]])
        XCTAssertEqual(Router.bodyLimit(for: "POST", path: "/v1/text/format"), 4_194_304)
    }
}
