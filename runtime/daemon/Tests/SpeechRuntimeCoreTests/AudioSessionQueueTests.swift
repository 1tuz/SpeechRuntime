import Foundation
import XCTest
@testable import SpeechRuntimeCore

final class AudioSessionQueueTests: XCTestCase {
    private actor Signal {
        private var value = false
        func set() { value = true }
        func isSet() -> Bool { value }
    }

    func testCancelledQueuedPushDoesNotReleaseHeldOwnerOrPassThirdPush() async throws {
        let table = SessionTable()
        await table.insert("stream", model: "alpha", config: [:], generation: 1)
        try await table.acquireAudio("stream") // delayed first push owns the lane

        let cancelledPush = Task {
            try await table.acquireAudio("stream")
            await table.releaseAudio("stream")
        }
        try await waitForQueueDepth(1, table: table)
        cancelledPush.cancel()
        do {
            try await cancelledPush.value
            XCTFail("cancelled queued push should not acquire the lane")
        } catch is CancellationError {
            // Expected; cancellation must not release the current owner's lane.
        }

        let thirdPushStarted = Signal()
        let thirdPush = Task {
            try await table.acquireAudio("stream")
            await thirdPushStarted.set()
            await table.releaseAudio("stream")
        }
        try await waitForQueueDepth(1, table: table)
        let startedBeforeRelease = await thirdPushStarted.isSet()
        XCTAssertFalse(startedBeforeRelease, "third push must wait for the first push to release")

        await table.releaseAudio("stream")
        try await thirdPush.value
        let startedAfterRelease = await thirdPushStarted.isSet()
        XCTAssertTrue(startedAfterRelease)
    }

    func testCancellationBeforeEnqueueAndAfterGrantDoesNotStrandLane() async throws {
        let table = SessionTable()
        await table.insert("stream", model: "alpha", config: [:], generation: 1)

        let cancelledBeforeStart = Task { try await table.acquireAudio("stream") }
        cancelledBeforeStart.cancel()
        do {
            try await cancelledBeforeStart.value
            XCTFail("a task cancelled before acquire must not take ownership")
        } catch is CancellationError {
            // Expected.
        }

        let granted = Signal()
        let cancelledAfterGrant = Task {
            try await table.acquireAudio("stream")
            await granted.set()
            do { try await Task.sleep(for: .seconds(30)) } catch {}
            await table.releaseAudio("stream")
        }
        try await waitForSignal(granted)
        cancelledAfterGrant.cancel()
        try await cancelledAfterGrant.value

        try await table.acquireAudio("stream")
        await table.releaseAudio("stream")
    }

    func testRemovingOrSweepingSessionResumesQueuedPushesAsCancelled() async throws {
        let table = SessionTable()
        await table.insert("removed", model: "alpha", config: [:], generation: 1)
        try await table.acquireAudio("removed")
        let queuedOnRemoved = Task { try await table.acquireAudio("removed") }
        try await waitForQueueDepth(1, table: table, id: "removed")
        await table.remove("removed")
        do {
            try await queuedOnRemoved.value
            XCTFail("removed session must not grant a queued request")
        } catch {
            // The session was removed, so the queued push must leave promptly.
        }

        await table.insert("expired", model: "alpha", config: [:], generation: 1)
        try await table.acquireAudio("expired")
        let queuedOnExpired = Task { try await table.acquireAudio("expired") }
        try await waitForQueueDepth(1, table: table, id: "expired")
        await table.markEnded("expired")
        _ = await table.sweep(now: Date().addingTimeInterval(SessionTable.endedGrace))
        do {
            try await queuedOnExpired.value
            XCTFail("swept session must not strand or grant a queued request")
        } catch {
            // Expiry removes the session and resolves every waiting continuation.
        }
    }

    private func waitForQueueDepth(
        _ depth: Int,
        table: SessionTable,
        id: String = "stream",
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = Date().addingTimeInterval(2)
        while await table.queuedAudioRequests(id) != depth, Date() < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        let actualDepth = await table.queuedAudioRequests(id)
        XCTAssertEqual(actualDepth, depth, file: file, line: line)
    }

    private func waitForSignal(_ signal: Signal, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(2)
        while !(await signal.isSet()), Date() < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        let isSet = await signal.isSet()
        XCTAssertTrue(isSet, file: file, line: line)
    }
}
