#if os(macOS)
import SpeechTextTools
import XCTest
@testable import SpeechRuntimeApp

final class BundledDictionaryTests: XCTestCase {
    func testBundledDictionaryResourceValidates() throws {
        let url = try XCTUnwrap(BundledDictionary.resourceURL())
        let data = try Data(contentsOf: url)
        let document = try JSONDecoder().decode(DictionaryDocument.self, from: data)
        try document.validate()
        XCTAssertGreaterThan(document.entries.count, 100)
    }

    func testInstallDefaultIfNeededSeedsMissingFile() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BundledDictionaryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictionaryStore(url: directory.appendingPathComponent("dictionary.json"))
        await BundledDictionary.installDefaultIfNeeded(store: store)
        let snapshot = try await store.load()
        XCTAssertFalse(snapshot.document.entries.isEmpty)
    }
}
#endif