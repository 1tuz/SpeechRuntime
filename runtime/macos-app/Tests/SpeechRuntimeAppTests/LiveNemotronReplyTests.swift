#if os(macOS)
import XCTest
@testable import SpeechRuntimeApp

final class LiveNemotronReplyTests: XCTestCase {
    func testEmptyTurnsAreAValidNoSpeakerResult() {
        let reply: [String: Any] = [
            "turns": [[String: Any]](),
            "segments": [["source": "system", "speaker_id": NSNull()]],
        ]

        guard case .failure(.noSpeakerTurns) = LiveNemotronReply.validate(reply, expectedSegmentCount: 1) else {
            return XCTFail("An empty turn list should be reported as no detected speakers")
        }
    }

    func testMalformedAnnotatedSegmentsRemainAnInvalidTimingError() {
        let reply: [String: Any] = [
            "turns": [["speaker_id": "remote:1"]],
            "segments": [["source": "microphone"]],
        ]

        guard case .failure(.invalidTiming) = LiveNemotronReply.validate(reply, expectedSegmentCount: 1) else {
            return XCTFail("Malformed annotation metadata should remain a timing error")
        }
    }

    func testValidSpeakerTurnAndSystemSegmentPassValidation() {
        let reply: [String: Any] = [
            "turns": [["speaker_id": "remote:1"]],
            "segments": [["source": "system", "speaker_id": "remote:1"]],
        ]

        guard case .success(let segments) = LiveNemotronReply.validate(reply, expectedSegmentCount: 1) else {
            return XCTFail("Valid annotation metadata should pass validation")
        }
        XCTAssertEqual(segments.count, 1)
    }
}
#endif
