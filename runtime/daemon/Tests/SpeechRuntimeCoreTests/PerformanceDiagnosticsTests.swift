import Foundation
import XCTest
@testable import SpeechRuntimeCore

final class PerformanceDiagnosticsTests: XCTestCase {
    private func withStore(_ body: (PerformanceStore, PerformanceProfiler) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = PerformanceStore(directory: folder)
        try body(store, PerformanceProfiler(store: store))
    }

    func testOffDoesNotCreateFilesAndRollingAverageIsBounded() throws {
        try withStore { store, profiler in
            XCTAssertNil(profiler.begin())
            profiler.tick(force: true)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.directory.path))
            let control = try store.setEnabled(true)
            profiler.tick()
            for i in 1...150 {
                profiler.record(profiler.begin(), stage: .batchInference, milliseconds: Double(i), failed: i == 150)
            }
            profiler.tick(force: true)
            let snapshot = try XCTUnwrap(store.snapshot(for: control, daemonPID: ProcessInfo.processInfo.processIdentifier))
            let metric = try XCTUnwrap(snapshot.metrics.first)
            XCTAssertEqual(metric.count, 100)
            XCTAssertEqual(metric.averageMs, 100.5, accuracy: 0.0001)
            XCTAssertEqual(metric.minimumMs, 51)
            XCTAssertEqual(metric.maximumMs, 150)
            XCTAssertEqual(metric.failures, 1)
            XCTAssertNil(store.snapshot(for: control, daemonPID: -1))
            XCTAssertGreaterThan(store.historyBytes, 0)
        }
    }

    func testClearRejectsOldInFlightSamplesAndDisableFlushesPartialMinute() throws {
        try withStore { store, profiler in
            _ = try store.setEnabled(true)
            profiler.tick()
            let old = try XCTUnwrap(profiler.begin())
            profiler.record(old, stage: .streamInference, milliseconds: 30)
            profiler.tick(force: true)
            let cleared = try store.clear()
            profiler.record(old, stage: .streamInference, milliseconds: 400)
            profiler.tick(force: true)
            XCTAssertEqual(store.historyBytes, 0)
            XCTAssertNil(store.snapshot(for: cleared, daemonPID: ProcessInfo.processInfo.processIdentifier))
            profiler.record(profiler.begin(), stage: .streamInference, milliseconds: 10)
            let disabled = try store.setEnabled(false)
            profiler.tick()
            XCTAssertNil(profiler.begin())
            XCTAssertNil(store.snapshot(for: disabled, daemonPID: ProcessInfo.processInfo.processIdentifier))
            XCTAssertGreaterThan(store.historyBytes, 0)
            let enabled = try store.setEnabled(true)
            profiler.tick()
            XCTAssertNil(store.snapshot(for: enabled, daemonPID: ProcessInfo.processInfo.processIdentifier))
        }
    }

    func testHistoryHasOnlyNumericAggregatesAndStrictByteLimit() throws {
        try withStore { store, profiler in
            let control = try store.setEnabled(true)
            profiler.tick()
            let metric = PerformanceMetric(stage: .batchInference, count: 100, averageMs: 42, lastMs: 41,
                                           minimumMs: 5, maximumMs: 180, failures: 0)
            let record = PerformanceHistoryRecord(historyGeneration: control.historyGeneration,
                from: Date(), to: Date(), daemonPID: 1, metrics: Array(repeating: metric, count: 19))
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            var line = try encoder.encode(record)
            line.append(10)
            let history = store.directory.appendingPathComponent("history.jsonl")
            var nearlyFull = Data()
            // Make the remaining capacity smaller than one realistic new record.
            while nearlyFull.count + line.count <= PerformanceStore.historyLimitBytes {
                nearlyFull.append(line)
            }
            try nearlyFull.write(to: history)
            let ticket = profiler.begin()
            profiler.recordWorkerReply(ticket, op: "transcribe", result: ["text": "private transcript", "asr_ms": 123, "queue_ms": 9])
            for stage in PerformanceStage.allCases { profiler.record(ticket, stage: stage, milliseconds: 123) }
            profiler.record(ticket, stage: .batchInference, milliseconds: .nan)
            profiler.tick(force: true)
            let data = try Data(contentsOf: history)
            XCTAssertLessThanOrEqual(data.count, PerformanceStore.historyLimitBytes)
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private transcript"))
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let lastLine = try XCTUnwrap(data.split(separator: 10).last)
            let last = try decoder.decode(PerformanceHistoryRecord.self, from: Data(lastLine))
            XCTAssertEqual(last.metrics.first(where: { $0.stage == .batchInference })?.count, 2)
            XCTAssertEqual(last.metrics.first(where: { $0.stage == .batchQueue })?.count, 2)
        }
    }

    func testRouteAllowlistExcludesHealthAndLongPolling() {
        XCTAssertNil(PerformanceStage.route(method: "GET", path: "/health"))
        XCTAssertNil(PerformanceStage.route(method: "GET", path: "/v1/streams/events"))
        XCTAssertNil(PerformanceStage.route(method: "POST", path: "/v1/audio/enhance"))
        XCTAssertEqual(PerformanceStage.route(method: "POST", path: "/v1/audio/transcriptions"), .batchRequest)
    }
}
