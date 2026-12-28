#if os(macOS)
import XCTest
@testable import SpeechRuntimeApp

final class LiveTranscriptReviewTests: XCTestCase {
    func testUndoTargetsOnlyAnUnchangedSegmentAndUsesUTF16() {
        let edit = LiveDictionaryEdit(segmentID: 1, range: NSRange(location: 3, length: 4),
                              from: "хельм", to: "Helm", expectedText: "😀 Helm готов")
        XCTAssertEqual(edit.applying(to: "😀 Helm готов"), "😀 хельм готов")
        XCTAssertNil(edit.applying(to: "😀 Helm изменён"))
        XCTAssertNil(edit.applying(to: "😀 хельм готов"))
    }

    @MainActor
    func testRawTextIsExportedOnlyWithExplicitConsent() throws {
        let segment = TranscriptSegment(id: 1, track: .microphone, start: 5, end: 6,
            streamID: "stream", speechStartMs: 100, lastVoiceMs: 200,
            endReason: "silence", speakerID: nil, rawText: "хельм", text: "Helm")
        let processed = try LiveTranscriptFiles.exportData([segment], includeRaw: false)
        let withRaw = try LiveTranscriptFiles.exportData([segment], includeRaw: true)
        XCTAssertFalse(String(decoding: processed, as: UTF8.self).contains("raw_text"))
        XCTAssertFalse(String(decoding: processed, as: UTF8.self).contains("хельм"))
        XCTAssertTrue(String(decoding: withRaw, as: UTF8.self).contains("raw_text"))
        XCTAssertTrue(String(decoding: withRaw, as: UTF8.self).contains("хельм"))
    }

    func testUndoRejectsInvalidOrMismatchedRange() {
        let wrong = LiveDictionaryEdit(segmentID: 1, range: NSRange(location: 0, length: 4),
                               from: "хельм", to: "Helm", expectedText: "Kafka")
        XCTAssertNil(wrong.applying(to: "Kafka"))
        let outside = LiveDictionaryEdit(segmentID: 1, range: NSRange(location: 100, length: 4),
                                 from: "хельм", to: "Helm", expectedText: "Helm")
        XCTAssertNil(outside.applying(to: "Helm"))
    }
}
#endif
