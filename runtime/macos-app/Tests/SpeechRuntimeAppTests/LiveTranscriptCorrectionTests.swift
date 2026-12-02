#if os(macOS)
import XCTest
import SpeechTextTools
@testable import SpeechRuntimeApp

final class LiveTranscriptCorrectionTests: XCTestCase {
    func testReviewedSelectionSavesAliasAndSurvivesAppendedTranscript() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictionaryStore(url: directory.appendingPathComponent("dictionary.json"))
        let correction = try LiveTranscriptCorrection(text: "😀 Хэльм", range: NSRange(location: 3, length: 5), replacement: "Helm")
        try await correction.save(store: store)
        let snapshot = try await store.load()
        XCTAssertTrue(snapshot.document.entries.contains { $0.canonical == "Helm" && $0.aliases.contains("Хэльм") })
        XCTAssertEqual(correction.applying(to: "😀 Хэльм готов"), "😀 Helm готов")
        XCTAssertNil(correction.applying(to: "😀 Тест готов"))
    }

    func testConflictingAliasDoesNotOverwriteDictionary() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictionaryStore(url: directory.appendingPathComponent("dictionary.json"))
        let before = try await store.load(createIfMissing: true)
        let correction = try LiveTranscriptCorrection(text: "хельм", range: NSRange(location: 0, length: 5), replacement: "Other")
        do { try await correction.save(store: store); XCTFail("Expected conflict") } catch { }
        let after = try await store.load()
        XCTAssertEqual(before.sourceData, after.sourceData)
    }

    func testReplacementThatIsAnExistingVariantJoinsThatEntry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictionaryStore(url: directory.appendingPathComponent("dictionary.json"))
        try await LiveTranscriptCorrection(text: "кавка", range: NSRange(location: 0, length: 5), replacement: "Kafka").save(store: store)
        // «кавка» already names Kafka, so the new spelling joins that entry instead of conflicting.
        try await LiveTranscriptCorrection(text: "кафка", range: NSRange(location: 0, length: 5), replacement: "кавка").save(store: store)
        let snapshot = try await store.load()
        let entry = try XCTUnwrap(snapshot.document.entries.first { $0.canonical == "Kafka" })
        XCTAssertEqual(entry.aliases, ["кавка", "кафка"])
        XCTAssertFalse(snapshot.document.entries.contains { $0.canonical == "кавка" })
        // The three starter entries plus the one created here.
        XCTAssertEqual(snapshot.document.entries.count, 4)
    }

    func testRejectsSubstringAndPunctuationThatCannotMatch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictionaryStore(url: directory.appendingPathComponent("dictionary.json"))
        for (text, range) in [("переход", NSRange(location: 0, length: 4)), ("слово,", NSRange(location: 0, length: 6))] {
            let correction = try LiveTranscriptCorrection(text: text, range: range, replacement: "исправление")
            do { try await correction.save(store: store); XCTFail("Expected unmatched selection") }
            catch LiveTranscriptCorrection.Failure.unmatchedSelection { }
        }
    }
}
#endif
