import Foundation
import XCTest
@testable import RuntimeUIModel

final class RuntimeSidecarSnapshotTests: XCTestCase {
    func testLegacyAndNewHealthContracts() throws {
        let old = try JSONDecoder().decode(RuntimeSnapshot.self, from: Data(#"{"ok":true}"#.utf8))
        XCTAssertNil(old.tts)
        XCTAssertEqual(old.defaultModel, GigaamModelSpec.id)
        let current = try JSONDecoder().decode(RuntimeSnapshot.self, from: Data(#"{"ok":true,"tts":{"pid":42,"loaded":false}}"#.utf8))
        XCTAssertEqual(current.tts?.pid, 42)
    }

    func testExplicitNullModelRemainsUnselected() throws {
        let current = try JSONDecoder().decode(RuntimeSnapshot.self, from: Data(#"{"ok":true,"default_model":null}"#.utf8))
        XCTAssertNil(current.defaultModel)
    }

    func testPartialOptionalMetadataDoesNotBreakHealth() throws {
        let current = try JSONDecoder().decode(RuntimeSnapshot.self, from: Data(#"{"ok":true,"tts":{"loaded":false}}"#.utf8))
        XCTAssertNil(current.tts?.pid)
    }
}
