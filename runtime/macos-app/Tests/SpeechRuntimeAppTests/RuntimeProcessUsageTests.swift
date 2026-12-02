#if os(macOS)
import XCTest
@testable import SpeechRuntimeApp

final class RuntimeProcessUsageTests: XCTestCase {
    private func row(_ pid: Int32, cpu: Double? = 10, rss: UInt64? = 100,
                     footprint: UInt64? = 300) -> RuntimeProcessRow {
        RuntimeProcessRow(role: .worker, pid: pid, cpuPercent: cpu,
                          rssBytes: rss, footprintBytes: footprint)
    }

    func testMemoryAndCPUAreIndependent() {
        let usage = RuntimeProcessUsage(rows: [row(1, cpu: 150), row(2, cpu: 12)], corePIDsKnown: true)
        XCTAssertEqual(usage.cpuPercent, 162)
        XCTAssertEqual(usage.rssBytes, 200)
        XCTAssertEqual(usage.footprintBytes, 600)
    }

    func testMissingCPUDoesNotHideMemory() {
        let usage = RuntimeProcessUsage(rows: [row(1, cpu: nil), row(2)], corePIDsKnown: true)
        XCTAssertNil(usage.cpuPercent)
        XCTAssertEqual(usage.footprintBytes, 600)
    }

    func testMissingMemoryIsNotZero() {
        let usage = RuntimeProcessUsage(rows: [row(1, rss: nil, footprint: nil), row(2)], corePIDsKnown: true)
        XCTAssertNil(usage.rssBytes)
        XCTAssertNil(usage.footprintBytes)
    }

    func testUnknownCoreScopeAndOverflowAreUnavailable() {
        XCTAssertNil(RuntimeProcessUsage(rows: [row(1)], corePIDsKnown: false).footprintBytes)
        XCTAssertNil(RuntimeProcessUsage(rows: [row(1, footprint: UInt64.max), row(2)], corePIDsKnown: true).footprintBytes)
    }
}
#endif
