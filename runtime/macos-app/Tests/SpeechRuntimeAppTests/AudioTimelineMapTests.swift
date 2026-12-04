#if os(macOS)
import XCTest
@testable import SpeechRuntimeApp

final class AudioTimelineMapTests: XCTestCase {
    func testMapsUtteranceTimesAcrossSeparateTracks() throws {
        var microphone = AudioTimelineMap()
        var system = AudioTimelineMap()
        microphone.append(startSample: 0, count: 16_000, captureTime: 101)
        system.append(startSample: 0, count: 16_000, captureTime: 100)
        XCTAssertEqual(try XCTUnwrap(microphone.time(atMilliseconds: 100)), 101.1, accuracy: 0.00001)
        XCTAssertEqual(try XCTUnwrap(system.time(atMilliseconds: 900)), 100.9, accuracy: 0.00001)
    }

    func testDoesNotInventTimingAcrossGapsOrSwitches() throws {
        var map = AudioTimelineMap()
        map.append(startSample: 0, count: 16_000, captureTime: 10)
        map.append(startSample: 16_000, count: 16_000, captureTime: nil)
        map.append(startSample: 32_000, count: 16_000, captureTime: 30)
        XCTAssertNil(map.time(atMilliseconds: 1_500))
        XCTAssertEqual(try XCTUnwrap(map.time(atMilliseconds: 2_500)), 30.5, accuracy: 0.00001)
        XCTAssertNil(map.time(atMilliseconds: 4_000))
    }

    func testLateFinalsUseArrivalOrderIfAnyTrackIsUntimed() {
        func segment(_ id: Int, _ start: TimeInterval?, _ track: AudioTrack) -> TranscriptSegment {
            TranscriptSegment(id: id, track: track, start: start, end: nil, streamID: nil,
                              speechStartMs: nil, lastVoiceMs: nil, endReason: nil,
                              speakerID: nil, rawText: "", text: "")
        }
        let arrived = [segment(0, 102, .microphone), segment(1, nil, .system),
                       segment(2, 101, .system), segment(3, nil, .microphone)]
        XCTAssertEqual(TranscriptSegment.inSpokenOrder(arrived).map(\.id), [0, 1, 2, 3])
        let fullyTimed = [segment(0, 102, .microphone), segment(1, 100, .system),
                          segment(2, 101, .system)]
        XCTAssertEqual(TranscriptSegment.inSpokenOrder(fullyTimed).map(\.id), [1, 2, 0])
    }
}
#endif
