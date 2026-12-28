import Foundation
import XCTest
@testable import SpeechRuntimeCore

final class StreamSequenceTests: XCTestCase {
    func testSweepKeepsAudioInFlightAndReapsAfterRelease() async throws {
        let sessions = SessionTable()
        await sessions.insert("s", model: "m", config: [:], generation: 1)
        try await sessions.acquireAudio("s")
        let future = Date().addingTimeInterval(SessionTable.abandonedTTL + 1)
        let busy = await sessions.sweep(now: future)
        XCTAssertTrue(busy.abandoned.isEmpty)
        await sessions.releaseAudio("s")
        let expired = await sessions.sweep(now: future)
        XCTAssertEqual(expired.abandoned, ["s"])
    }

    func testDuplicateAndSequenceValidation() async throws {
        let sessions = SessionTable()
        await sessions.insert("s", model: "m", config: [:], generation: 1)
        let first = Data([1])
        let other = Data([2])
        let initial = try await sessions.checkSequence("s", sequence: 0, digest: first)
        XCTAssertNil(initial)
        _ = await sessions.addedSamples("s", count: 160)
        await sessions.commitSequence("s", sequence: 0, digest: first)
        let duplicate = try await sessions.checkSequence("s", sequence: 0, digest: first)
        XCTAssertEqual(duplicate, 160)
        for (sequence, digest) in [(0, other), (2, first)] {
            do { _ = try await sessions.checkSequence("s", sequence: sequence, digest: digest); XCTFail("invalid sequence accepted") }
            catch {}
        }
        do { _ = try await sessions.checkSequence("s", sequence: nil, digest: first); XCTFail("mixed mode accepted") }
        catch {}
        let next = try await sessions.checkSequence("s", sequence: 1, digest: other)
        XCTAssertNil(next)
    }
}
