import Foundation
import XCTest
@testable import RuntimeUIModel

final class UpdateAvailabilityTests: XCTestCase {
    private func snapshot(_ models: String, streams: Int = 0, tts: String = "null") throws -> RuntimeSnapshot {
        try JSONDecoder().decode(RuntimeSnapshot.self, from: Data("""
        {"ok":true,"streams":\(streams),"worker":{"pid":42,"models":\(models)},"tts":\(tts)}
        """.utf8))
    }
    func testOffAndUnknownHealth() {
        XCTAssertEqual(UpdateAvailability.evaluate(busy: false, running: false, snapshot: nil, prewarming: false), .ready)
        XCTAssertEqual(UpdateAvailability.evaluate(busy: false, running: true, snapshot: nil, prewarming: false), .unknownHealth)
    }
    func testAllModelsAndQueues() throws {
        let idle = try snapshot("[{\"model\":\"default\",\"loaded\":false}]")
        XCTAssertEqual(UpdateAvailability.evaluate(busy: false, running: true, snapshot: idle, prewarming: false), .ready)
        let loaded = try snapshot("[{\"model\":\"secondary\",\"loaded\":true}]")
        XCTAssertEqual(UpdateAvailability.evaluate(busy: false, running: true, snapshot: loaded, prewarming: false), .modelResident)
        let queued = try snapshot("[{\"model\":\"secondary\",\"queued_batch\":1}]")
        XCTAssertEqual(UpdateAvailability.evaluate(busy: false, running: true, snapshot: queued, prewarming: false), .activeSession)
        XCTAssertEqual(UpdateAvailability.evaluate(busy: false, running: true, snapshot: try snapshot("[]", streams: 1), prewarming: false), .activeSession)
        XCTAssertEqual(UpdateAvailability.evaluate(busy: false, running: true, snapshot: idle, prewarming: true), .modelResident)
    }
}
