#if os(macOS)
import XCTest
@testable import SpeechRuntimeApp

final class LiveNemotronCadenceTests: XCTestCase {
    func testSchedulesFirstSnapshotAfterWarmupAndWaitsForAudioContainingTheLatestFinal() {
        XCTAssertFalse(LiveNemotronCadence.shouldSchedule(
            audioSamples: 4 * 16_000, latestSpeechEndSample: 3 * 16_000, lastScheduledSample: 0))
        XCTAssertFalse(LiveNemotronCadence.shouldSchedule(
            audioSamples: 5 * 16_000, latestSpeechEndSample: 6 * 16_000, lastScheduledSample: 0))
        XCTAssertTrue(LiveNemotronCadence.shouldSchedule(
            audioSamples: 5 * 16_000, latestSpeechEndSample: 5 * 16_000, lastScheduledSample: 0))
    }

    func testSubsequentSnapshotsRequireFifteenMoreSecondsOfAudio() {
        XCTAssertFalse(LiveNemotronCadence.shouldSchedule(
            audioSamples: 19 * 16_000, latestSpeechEndSample: 18 * 16_000,
            lastScheduledSample: 5 * 16_000))
        XCTAssertTrue(LiveNemotronCadence.shouldSchedule(
            audioSamples: 20 * 16_000, latestSpeechEndSample: 19 * 16_000,
            lastScheduledSample: 5 * 16_000))
    }

    func testBusySnapshotRetriesAndReturnsOnSuccess() async throws {
        var attempts = 0
        var waits: [UInt64] = []
        let result = try await LiveNemotronRetryPolicy.run(phase: .live, perform: {
            attempts += 1
            if attempts == 1 { throw RetryError("diarization is already running") }
            return "turns"
        }, wait: { nanoseconds in
            waits.append(nanoseconds)
        })

        XCTAssertEqual(result, "turns")
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(waits, [500_000_000])
    }

    func testNonBusyFailureIsNotRetried() async {
        var attempts = 0
        do {
            _ = try await LiveNemotronRetryPolicy.run(phase: .final, perform: {
                attempts += 1
                throw RetryError("connection refused")
            }, wait: { _ in XCTFail("A transient non-busy error should not be retried") })
            XCTFail("Expected the API failure to propagate")
        } catch {
            XCTAssertEqual(error.localizedDescription, "connection refused")
        }
        XCTAssertEqual(attempts, 1)
    }

    func testFinalRetryBudgetIsBoundedToAboutSeventyFiveSeconds() {
        let error = RetryError("diarization is already running")
        let delays = (0..<11).compactMap {
            LiveNemotronRetryPolicy.delay(for: error, phase: .final, retriesUsed: $0)
        }
        XCTAssertEqual(delays.count, 10)
        XCTAssertEqual(delays.reduce(0, +), 75.5, accuracy: 0.0001)
    }

    private struct RetryError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}
#endif
