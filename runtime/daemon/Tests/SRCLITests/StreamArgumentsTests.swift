import XCTest
@testable import SRCLI

final class StreamArgumentsTests: XCTestCase {
    func testSpeedRequiresPositiveFiniteNumber() throws {
        XCTAssertEqual(try CLI.streamSpeed([]), 1)
        XCTAssertEqual(try CLI.streamSpeed(["--realtime", "0.5"]), 0.5)
        for value in ["0", "-1", "nan", "inf", "no", "1e-300"] {
            XCTAssertThrowsError(try CLI.streamSpeed(["--realtime", value]))
        }
        XCTAssertThrowsError(try CLI.streamSpeed(["--realtime"]))
    }
    func testDoctorModelAndCapabilityWithCatalogFixture() throws {
        let rows: [[String: Any]] = [["model": "a", "loaded": false, "loading": true,
                                      "path": "/private/model", "capabilities": ["streaming_sessions": true]]]
        let report = try CLI.doctorReport(rows: rows, model: "a", capability: "streaming_sessions")
        XCTAssertEqual(report["model_state"] as? String, "loading")
        XCTAssertFalse(String(describing: report).contains("/private"))
        XCTAssertThrowsError(try CLI.doctorReport(rows: rows, model: "missing", capability: nil))
        XCTAssertThrowsError(try CLI.doctorReport(rows: rows, model: "a", capability: "word_timestamps"))
    }
}
