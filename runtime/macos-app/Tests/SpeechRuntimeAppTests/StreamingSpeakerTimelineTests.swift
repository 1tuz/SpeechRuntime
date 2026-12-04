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
        XCTAssertEqual(timeline.speakerID(startMs: 1000, endMs: 1200), "remote:2")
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

    func testReplacingRemoteTurnsReindexesAndDropsThePreviousSnapshot() {
        var timeline = StreamingSpeakerTimeline()
        XCTAssertTrue(timeline.append(speaker: 0, startMs: 0, endMs: 100))

        XCTAssertTrue(timeline.replace(remoteTurns: [(speaker: 2, startMs: 200, endMs: 300)]))

        XCTAssertEqual(timeline.speakerID(startMs: 10, endMs: 50), "remote:2")
        XCTAssertEqual(timeline.speakerID(startMs: 210, endMs: 290), "remote:2")
    }

    func testSegmentsInGapsUseTheNearestTurnLikeTheDaemon() {
        var timeline = StreamingSpeakerTimeline()
        XCTAssertTrue(timeline.replace(remoteTurns: [
            (speaker: 2, startMs: 0, endMs: 100),
            (speaker: 1, startMs: 900, endMs: 1_000),
        ]))

        XCTAssertEqual(timeline.speakerID(startMs: 400, endMs: 500), "remote:2")
    }

    func testEquidistantGapUsesLowerSpeakerNumber() {
        var timeline = StreamingSpeakerTimeline()
        XCTAssertTrue(timeline.replace(remoteTurns: [
            (speaker: 4, startMs: 0, endMs: 100),
            (speaker: 2, startMs: 300, endMs: 400),
        ]))

        XCTAssertEqual(timeline.speakerID(startMs: 190, endMs: 210), "remote:2")
    }

    func testInvalidReplacementLeavesThePreviousSnapshotIntact() {
        var timeline = StreamingSpeakerTimeline()
        XCTAssertTrue(timeline.append(speaker: 0, startMs: 0, endMs: 100))

        XCTAssertFalse(timeline.replace(remoteTurns: [(speaker: 0, startMs: 200, endMs: 300)]))

        XCTAssertEqual(timeline.speakerID(startMs: 10, endMs: 50), "remote:1")
    }
}
#endif
