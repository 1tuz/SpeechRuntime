#if os(macOS)
import XCTest
import SpeechTextTools
@testable import SpeechRuntimeApp

final class LiveTranscriptCorrectionTests: XCTestCase {
    func testCorrectionAnchorSurvivesLateSegmentSorting() throws {
        let target = TranscriptSegment(id: 10, track: .microphone, start: 2, end: 3,
                                       streamID: nil, speechStartMs: nil, lastVoiceMs: nil,
                                       endReason: nil, speakerID: nil, rawText: "😀 Хэльм", text: "😀 Хэльм")
        let range = NSRange(location: 3, length: 5)
        let anchor = try XCTUnwrap(LiveTranscriptCorrectionAnchor.resolve(
            range: range, segments: [target], renderedPieces: [target.text], separators: []))
        let correction = try LiveTranscriptCorrection(text: target.text, range: range, replacement: "Helm")

        let lateEarlierSegment = TranscriptSegment(id: 11, track: .system, start: 1, end: 1.5,
                                                   streamID: nil, speechStartMs: nil, lastVoiceMs: nil,
                                                   endReason: nil, speakerID: nil, rawText: "раньше", text: "раньше")
        var reordered = TranscriptSegment.inSpokenOrder([target, lateEarlierSegment])
        XCTAssertEqual(reordered.map(\.id), [11, 10])
        XCTAssertTrue(LiveTranscriptCorrectionAnchor.apply(correction, anchor: anchor, to: &reordered))
        XCTAssertEqual(reordered.first(where: { $0.id == 10 })?.text, "😀 Helm")
        XCTAssertEqual(reordered.first(where: { $0.id == 11 })?.text, "раньше")
    }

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

    func testRejectsSubstringAndPunctuationInsideSelection() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictionaryStore(url: directory.appendingPathComponent("dictionary.json"))
        for (text, range) in [("переход", NSRange(location: 0, length: 4)), ("слово, фраза", NSRange(location: 0, length: 12))] {
            let correction = try LiveTranscriptCorrection(text: text, range: range, replacement: "исправление")
            do { try await correction.save(store: store); XCTFail("Expected unmatched selection") }
            catch LiveTranscriptCorrection.Failure.unmatchedSelection { }
        }
    }

    func testSelectionWithOuterPunctuationSavesTermAndPreservesPunctuation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictionaryStore(url: directory.appendingPathComponent("dictionary.json"))
        let text = "«хэльм,»"
        let range = NSRange(location: 0, length: (text as NSString).length)
        let correction = try LiveTranscriptCorrection(text: text, range: range, replacement: "«Helm,»")
        XCTAssertEqual(correction.dictionarySource, "хэльм")
        XCTAssertEqual(correction.dictionaryTarget, "Helm")

        try await correction.save(store: store)
        let snapshot = try await store.load()
        XCTAssertTrue(snapshot.document.entries.contains { $0.canonical == "Helm" && $0.aliases.contains("хэльм") })
        XCTAssertEqual(correction.applying(to: text), "«Helm,»")

        var current = [TranscriptSegment(id: 12, track: .microphone, start: 0, end: 1,
                                         streamID: nil, speechStartMs: nil, lastVoiceMs: nil,
                                         endReason: nil, speakerID: nil, rawText: text, text: text)]
        let anchor = try XCTUnwrap(LiveTranscriptCorrectionAnchor.resolve(
            range: range, segments: current, renderedPieces: [text], separators: []))
        XCTAssertTrue(LiveTranscriptCorrectionAnchor.apply(correction, anchor: anchor, to: &current))
        XCTAssertEqual(current[0].text, "«Helm,»")

        let nextSegment = try TranscriptNormalizer.normalize("хэльм готов", document: snapshot.document, cleanup: false)
        XCTAssertEqual(nextSegment.text, "Helm готов")
        XCTAssertEqual(nextSegment.edits.count, 1)
    }
}
#endif
