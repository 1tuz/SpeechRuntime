import Foundation
import XCTest
@testable import RuntimeUIModel

final class RuntimeSidecarSnapshotTests: XCTestCase {
    func testLegacyAndNewHealthContracts() throws {
        let old = try JSONDecoder().decode(RuntimeSnapshot.self, from: Data(#"{"ok":true}"#.utf8))
        XCTAssertNil(old.tts)
        XCTAssertNil(old.enhancement)
        let current = try JSONDecoder().decode(RuntimeSnapshot.self, from: Data(#"{"ok":true,"tts":{"pid":42,"loaded":false},"enhancement":{"pid":43,"loaded":true}}"#.utf8))
        XCTAssertEqual(current.tts?.pid, 42)
        XCTAssertEqual(current.enhancement?.pid, 43)
    }

    func testPartialOptionalMetadataDoesNotBreakHealth() throws {
        let current = try JSONDecoder().decode(RuntimeSnapshot.self, from: Data(#"{"ok":true,"tts":{"loaded":false},"enhancement":null}"#.utf8))
        XCTAssertNil(current.tts?.pid)
        XCTAssertNil(current.enhancement)
    }
}
