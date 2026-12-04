import XCTest
@testable import SpeechTextTools

final class TranscriptFormatterTests: XCTestCase {
    func testCleanupPreservesRawTextAndExistingPunctuation() throws {
        let raw = "Kubernetes,  Istio!"
        let result = try TranscriptFormatter.format(
            rawText: raw,
            options: .init(cleanup: true)
        )
        XCTAssertEqual(result.rawText, raw)
        XCTAssertEqual(result.formattedText, "Kubernetes, Istio!")
        XCTAssertTrue(result.formattedText.hasSuffix("!"))
    }

    func testCleanupPreservesExplicitWindowParagraphs() throws {
        let raw = "Kubernetes,  Istio!\n\nPostgreSQL,  Helm."
        let result = try TranscriptFormatter.format(
            rawText: raw,
            options: .init(cleanup: true)
        )
        XCTAssertEqual(result.formattedText, "Kubernetes, Istio!\n\nPostgreSQL, Helm.")
    }

    func testMeasuredVADPauseCreatesParagraphWithoutChangingWords() throws {
        let raw = "start deployment finish rollout"
        let segments = [
            TranscriptFormattingSegment(rawText: "start deployment", source: "mic", streamID: "mic-1",
                                         speechStartMs: 100, lastVoiceMs: 900, endReason: "silence"),
            TranscriptFormattingSegment(rawText: "finish rollout", source: "mic", streamID: "mic-1",
                                         speechStartMs: 4_000, lastVoiceMs: 4_800, endReason: "client_end"),
        ]
        let result = try TranscriptFormatter.format(
            rawText: raw, segments: segments, options: .init(paragraphPauseMs: 2_000)
        )
        XCTAssertEqual(result.rawText, raw)
        XCTAssertEqual(result.formattedText, "start deployment\n\nfinish rollout")
        XCTAssertEqual(result.segments[1].pauseBeforeMs, 3_100)
    }

    func testMissingVADMetadataDoesNotInventParagraph() throws {
        let raw = "first, second!"
        let result = try TranscriptFormatter.format(
            rawText: raw,
            segments: [
                TranscriptFormattingSegment(rawText: "first,"),
                TranscriptFormattingSegment(rawText: "second!"),
            ]
        )
        XCTAssertEqual(result.formattedText, raw)
        XCTAssertNil(result.segments.last?.pauseBeforeMs)
    }

    func testNonSilenceEndpointDoesNotBecomePauseAndSpeakerChangeBreaksParagraph() throws {
        let raw = "speaker one speaker two"
        let result = try TranscriptFormatter.format(
            rawText: raw,
            segments: [
                TranscriptFormattingSegment(rawText: "speaker one", source: "system", streamID: "sys",
                                             speechStartMs: 100, lastVoiceMs: 500,
                                             endReason: "max_utterance", speakerID: "remote:1"),
                TranscriptFormattingSegment(rawText: "speaker two", source: "system", streamID: "sys",
                                             speechStartMs: 5_000, lastVoiceMs: 5_500,
                                             endReason: "client_end", speakerID: "remote:2"),
            ]
        )
        XCTAssertNil(result.segments.last?.pauseBeforeMs)
        XCTAssertEqual(result.formattedText, "speaker one\n\nspeaker two")
    }

    func testDictionaryEditsUseUTF16OffsetsAndRawTextStaysExact() throws {
        let raw = "🙂 C plus plus"
        let document = DictionaryDocument(entries: [
            .init(id: "cpp", canonical: "C++", aliases: ["C plus plus"]),
        ])
        let result = try TranscriptFormatter.format(
            rawText: raw, document: document,
            options: .init(applyDictionary: true)
        )
        XCTAssertEqual(result.rawText, raw)
        XCTAssertEqual(result.formattedText, "🙂 C++")
        XCTAssertEqual(result.edits.first?.start, 3, "UTF-16: emoji occupies two code units")
        XCTAssertEqual(result.edits.first?.from, "C plus plus")
    }

    func testUnmatchedSegmentsAreRejectedInsteadOfDroppingText() {
        XCTAssertThrowsError(try TranscriptFormatter.format(
            rawText: "original text",
            segments: [TranscriptFormattingSegment(rawText: "invented text")]
        ))
    }

    func testWireCodableUsesSnakeCaseForAPIFields() throws {
        let input = TranscriptFormattingSegment(rawText: "hello", streamID: "stream-1",
                                                speechStartMs: 16, lastVoiceMs: 32,
                                                endReason: "silence", speakerID: "remote:1")
        let encodedInput = try JSONSerialization.jsonObject(with: JSONEncoder().encode(input)) as? [String: Any]
        XCTAssertEqual(encodedInput?["raw_text"] as? String, "hello")
        XCTAssertEqual(encodedInput?["stream_id"] as? String, "stream-1")
        XCTAssertEqual(encodedInput?["speech_start_ms"] as? Int, 16)
        XCTAssertEqual(encodedInput?["speaker_id"] as? String, "remote:1")

        let result = try TranscriptFormatter.format(rawText: "hello", segments: [input])
        let encodedResult = try JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? [String: Any]
        XCTAssertEqual(encodedResult?["raw_text"] as? String, "hello")
        XCTAssertEqual(encodedResult?["formatted_text"] as? String, "hello")
        let segment = (encodedResult?["segments"] as? [[String: Any]])?.first
        XCTAssertEqual(segment?["raw_text"] as? String, "hello")
        XCTAssertEqual(segment?["stream_id"] as? String, "stream-1")
    }

    func testLongTextFormatsWithinBoundedLimits() throws {
        let raw = String(repeating: "Kubernetes,  PostgreSQL! ", count: 6_000)
        let result = try TranscriptFormatter.format(rawText: raw, options: .init(cleanup: true))
        XCTAssertEqual(result.rawText, raw)
        XCTAssertEqual(result.formattedText, String(repeating: "Kubernetes, PostgreSQL! ", count: 6_000))
    }
}
