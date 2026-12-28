import Foundation
import XCTest
@testable import SpeechRuntimeCore

final class ProtocolV2Tests: XCTestCase {
    // MARK: - SessionEventBuffer

    private func event(_ name: String) -> WorkerClient.SessionEvent {
        WorkerClient.SessionEvent(name: name, data: [:])
    }

    func testBufferCapsAtTwentyThousandEvents() {
        var buffer = SessionEventBuffer()
        for index in 0..<(SessionEventBuffer.cap + 500) {
            buffer.append(event(index.isMultiple(of: 2) ? "utterance" : "final"))
        }
        XCTAssertEqual(buffer.events.count, SessionEventBuffer.cap, "buffer must stay at the cap")
        XCTAssertEqual(buffer.totalCount, SessionEventBuffer.cap + 500, "total count still advances cursors")
        XCTAssertEqual(buffer.droppedCount, 500)
        // A cursor at the newest event returns nothing new but still advances.
        let (events, next) = buffer.slice(since: buffer.totalCount)
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(next, buffer.totalCount)
    }

    func testBufferSliceAfterDroppedEventsReturnsRetainedTail() {
        var buffer = SessionEventBuffer()
        for _ in 0..<(SessionEventBuffer.cap + 10) { buffer.append(event("final")) }
        // Oldest 10 fell off; a stale cursor still gets everything retained.
        let (events, next) = buffer.slice(since: 5)
        XCTAssertEqual(events.count, SessionEventBuffer.cap)
        XCTAssertEqual(next, SessionEventBuffer.cap + 10)
    }

    func testBufferDropsOldestWhenByteCapExceeded() {
        var buffer = SessionEventBuffer()
        let filler = String(repeating: "a", count: 64 * 1024)
        let perEvent = SessionEventBuffer.estimateBytes(
            of: WorkerClient.SessionEvent(name: "final", data: ["text": filler]))
        let total = SessionEventBuffer.byteCap / perEvent + 40
        for _ in 0..<total { buffer.append(WorkerClient.SessionEvent(name: "final", data: ["text": filler])) }
        XCTAssertGreaterThan(buffer.droppedCount, 0, "byte cap must force drops")
        XCTAssertLessThanOrEqual(buffer.bufferedBytes, SessionEventBuffer.byteCap)
        XCTAssertEqual(buffer.bufferedBytes, perEvent * buffer.events.count)
        XCTAssertEqual(buffer.totalCount, total, "total count still advances cursors")
        XCTAssertEqual(buffer.events.count + buffer.droppedCount, total)
        let (events, next) = buffer.slice(since: buffer.droppedCount)
        XCTAssertEqual(events.count, buffer.events.count, "cursor at the drop point returns the retained tail")
        XCTAssertEqual(next, total)
    }

    func testEndedSessionExpiresAfterTTL() {
        var buffer = SessionEventBuffer()
        let endedAt = Date()
        buffer.append(event("final"))
        buffer.markEnded(at: endedAt)
        XCTAssertFalse(buffer.isExpired(now: endedAt.addingTimeInterval(299)))
        XCTAssertTrue(buffer.isExpired(now: endedAt.addingTimeInterval(300)))
        // Never-ended sessions are never reaped by the TTL path.
        var live = SessionEventBuffer()
        live.append(event("final"))
        XCTAssertFalse(live.isExpired(now: endedAt.addingTimeInterval(3_600)))
    }

    func testEndedEventMarksBufferEnded() {
        var buffer = SessionEventBuffer()
        buffer.append(event("final"))
        XCTAssertFalse(buffer.ended)
        buffer.append(event("ended"))
        XCTAssertTrue(buffer.ended)
        XCTAssertEqual(buffer.endedAt != nil, true)
    }

    // MARK: - OpNames

    func testOpNamesTakeRemovesEntry() {
        let names = OpNames()
        names.insert(7, "session_end")
        XCTAssertEqual(names.take(7), "session_end")
        XCTAssertNil(names.take(7), "a second take must return nil")
    }

    // MARK: - StreamLatency arithmetic

    func testLatencyStagesSumMatchesE2E() {
        // e2e 1000 ms, silence 600 ms of audio fed at 3x -> 200 ms wall, queue 100, asr 300.
        let stages = StreamLatency.stages(
            fed: Date(timeIntervalSinceNow: -1),
            receipt: Date(),
            silenceAudioMs: 600,
            queueMs: 100,
            asrMs: 300,
            speed: 3
        )
        XCTAssertEqual(stages.e2eMs, 1000)
        XCTAssertEqual(stages.silenceMs, 200)
        XCTAssertEqual(stages.queueMs, 100)
        XCTAssertEqual(stages.asrMs, 300)
        XCTAssertEqual(stages.deliveryMs, 400)
        XCTAssertEqual(stages.rawDeliveryMs, 400)
    }

    func testLatencyDeliveryClampedToZeroButRawKept() {
        // Stages over-explain e2e (500 - 300 - 200 - 100 = -100): clamp display, keep raw.
        let stages = StreamLatency.stages(
            fed: Date(timeIntervalSinceNow: -0.5),
            receipt: Date(),
            silenceAudioMs: 300,
            queueMs: 200,
            asrMs: 100,
            speed: 1
        )
        XCTAssertEqual(stages.e2eMs, 500)
        XCTAssertEqual(stages.deliveryMs, 0, "negative delivery must be clamped for display")
        XCTAssertEqual(stages.rawDeliveryMs, -100)
    }

    func testLatencyZeroSpeedFallsBackToRealtime() {
        let stages = StreamLatency.stages(
            fed: Date(timeIntervalSinceNow: -0.4),
            receipt: Date(),
            silenceAudioMs: 400,
            queueMs: 0,
            asrMs: 0,
            speed: 0
        )
        XCTAssertEqual(stages.silenceMs, 400)
        XCTAssertEqual(stages.deliveryMs, 0)
    }

    // MARK: - IdlePolicy

    func testPruneStreamsDropsDeadGenerationOnly() async {
        let idle = IdlePolicy()
        await idle.streamOpened("dead", model: "dead-model", generation: 1)
        await idle.streamOpened("live", model: "live-model", generation: 2)
        await idle.pruneStreams(before: 2)
        let candidates = await idle.modelsToUnload(idle: 0) { _ in true }
        XCTAssertTrue(candidates.contains("dead-model"), "dead-generation stream must not pin the model")
        XCTAssertFalse(candidates.contains("live-model"), "live stream must keep its model busy")
    }

    // MARK: - RuntimeConfig

    private func tempConfig(_ json: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sr-config-\(UUID().uuidString).json")
        try json.data(using: .utf8)!.write(to: url)
        return url
    }

    func testConfigRejectsNonPositiveBatchChunkMs() throws {
        let url = try tempConfig(#"{"models":{},"batchChunkMs":0}"#)
        XCTAssertThrowsError(try RuntimeConfig.load(at: url))
        try FileManager.default.removeItem(at: url)
    }

    func testConfigDefaultsBatchChunkMsToTenSeconds() throws {
        let url = try tempConfig(#"{"models":{}}"#)
        let config = try RuntimeConfig.load(at: url)
        XCTAssertEqual(config.batchChunkMs, 10_000, "absent field keeps the default")
        try FileManager.default.removeItem(at: url)
    }

    // MARK: - Models capabilities

    func testConfiguredModelsAdvertiseHonestCapabilities() async throws {
        // A full round trip through the real Router: the capabilities block must ship with
        // every model row of GET /v1/models, even when the worker is unreachable (the
        // listing works without any model loaded).
        let json = """
        {"models":{"alpha":{"path":"/tmp/a.gguf","backend":"ane","languages":["ru"]}}}
        """
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let router = Router(
            token: AuthToken(value: "test-token"),
            worker: WorkerClient(workerPath: "/nonexistent/sr-worker") { _ in },
            config: { RuntimeConfig(jsonObject: object) },
            idle: IdlePolicy(),
            log: { _ in }
        )
        let request = HTTPRequest(
            method: "GET",
            path: "/v1/models",
            query: [:],
            headers: ["authorization": "Bearer test-token"],
            body: Data()
        )
        let response = await router.handle(request)
        let payload = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: response.body) as? [String: Any]
        )
        let models = try XCTUnwrap(payload["models"] as? [[String: Any]])
        XCTAssertEqual(models.count, 1)
        let openAIModels = try XCTUnwrap(payload["data"] as? [[String: Any]])
        XCTAssertEqual(payload["object"] as? String, "list")
        XCTAssertEqual(openAIModels.map { $0["id"] as? String }, ["alpha"])
        let row = try XCTUnwrap(models.first)
        XCTAssertEqual(row["model"] as? String, "alpha")
        let capabilities = try XCTUnwrap(row["capabilities"] as? [String: Bool])
        XCTAssertEqual(capabilities.count, 5, "the contract advertises exactly these five fields")
        XCTAssertEqual(capabilities["batch_transcription"], true)
        XCTAssertEqual(capabilities["streaming_sessions"], true)
        XCTAssertEqual(capabilities["interim_results"], false, "only finals after endpointing; no interim hypotheses")
        XCTAssertEqual(capabilities["word_timestamps"], false, "token start times are not word boundaries")
        XCTAssertEqual(capabilities["diarization"], false)
    }
}
