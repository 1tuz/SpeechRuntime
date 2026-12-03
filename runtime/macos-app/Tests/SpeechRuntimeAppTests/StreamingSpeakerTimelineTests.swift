#if os(macOS)
import XCTest
@testable import SpeechRuntimeApp

final class StreamingSpeakerTimelineTests: XCTestCase {
    func testLateTurnsAnnotateOnlyOverlappingSegments() {
        var timeline = StreamingSpeakerTimeline()
        XCTAssertNil(timeline.speakerID(startMs: 200, endMs: 900))
        XCTAssertTrue(timeline.append(speaker: 0, startMs: 100, endMs: 500))
        XCTAssertTrue(timeline.append(speaker: 1, startMs: 500, endMs: 1000))
        XCTAssertEqual(timeline.speakerID(startMs: 200, endMs: 900), "remote:2")
        XCTAssertNil(timeline.speakerID(startMs: 1000, endMs: 1200))
    }

    func testInvalidTurnsAndDuplicatesDoNotChangeSpeaker() {
        var timeline = StreamingSpeakerTimeline()
        XCTAssertFalse(timeline.append(speaker: 8, startMs: 0, endMs: 5))
        XCTAssertFalse(timeline.append(speaker: 0, startMs: 20, endMs: 20))
        XCTAssertTrue(timeline.append(speaker: 0, startMs: 0, endMs: 100))
        XCTAssertTrue(timeline.append(speaker: 0, startMs: 0, endMs: 100))
        XCTAssertTrue(timeline.append(speaker: 1, startMs: 0, endMs: 100))
        XCTAssertEqual(timeline.speakerID(startMs: 1, endMs: 99), "remote:1")
    }
}
#endif
