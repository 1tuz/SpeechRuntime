import Foundation
import XCTest
@testable import SRCLI
@testable import SpeechRuntimeCore

final class PerformanceCLITests: XCTestCase {
    func testEnableDisableAndClearOperateOnSharedStore() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("PerformanceCLITests-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let args = ["--directory", directory.path]

        XCTAssertTrue(try PerformanceCLI.run(["enable"] + args).contains("enabled"))
        XCTAssertTrue(PerformanceStore(directory: directory).control().enabled)
        XCTAssertTrue(try PerformanceCLI.run(["disable"] + args).contains("history retained"))
        XCTAssertFalse(PerformanceStore(directory: directory).control().enabled)
        _ = try PerformanceCLI.run(["enable"] + args)
        let control = try PerformanceStore(directory: directory).clear()
        XCTAssertTrue(try PerformanceCLI.run(["clear"] + args).contains("enabled=true"))
        XCTAssertTrue(PerformanceStore(directory: directory).control().enabled)
        XCTAssertNotEqual(control.generation, PerformanceStore(directory: directory).control().generation)
    }

    func testStatusPrintsCurrentGenerationMetricsAndWaitingState() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("PerformanceCLIStatus-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PerformanceStore(directory: directory)
        _ = try store.setEnabled(true)
        let control = store.control()
        let metric = PerformanceMetric(stage: .batchInference, count: 3, averageMs: 42.5,
                                       lastMs: 51, minimumMs: 30, maximumMs: 51, failures: 1)
        let snapshot = PerformanceSnapshot(generation: control.generation, daemonPID: 123,
                                           updatedAt: Date(timeIntervalSince1970: 1_000), metrics: [metric])
        let bytes = try JSONEncoder().encode(snapshot)
        try bytes.write(to: directory.appendingPathComponent("snapshot.json"))

        let output = try PerformanceCLI.run(["status", "--directory", directory.path], now: Date(timeIntervalSince1970: 1_005))
        XCTAssertTrue(output.contains("enabled"), output)
        XCTAssertTrue(output.contains("daemon pid 123, updated 5s ago"), output)
        XCTAssertTrue(output.contains("batchInference"), output)
        XCTAssertTrue(output.contains("42.5"), output)
        XCTAssertTrue(output.contains("failures"), output)

        var stale = snapshot
        stale = PerformanceSnapshot(generation: UUID(), daemonPID: stale.daemonPID, updatedAt: stale.updatedAt, metrics: stale.metrics)
        try JSONEncoder().encode(stale).write(to: directory.appendingPathComponent("snapshot.json"))
        XCTAssertTrue(try PerformanceCLI.run(["status", "--directory", directory.path]).contains("waiting for the daemon snapshot"))
    }

    func testStatusWhenDisabledAndRejectsMalformedArguments() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("PerformanceCLIDisabled-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = try PerformanceCLI.run(["status", "--directory", directory.path])
        XCTAssertTrue(output.contains("disabled"), output)
        XCTAssertTrue(output.contains("unavailable while disabled"), output)

        XCTAssertThrowsError(try PerformanceCLI.run(["status", "--directory"]))
        XCTAssertThrowsError(try PerformanceCLI.run(["enable", "--unknown"]))
        XCTAssertThrowsError(try PerformanceCLI.run(["bogus"]))
    }
}
