import XCTest
@testable import SpeechRuntimeApp

final class ModelComparisonTests: XCTestCase {
    func testWordErrorRate() {
        XCTAssertEqual(wordErrorRate(reference: "Привет, Kubernetes!", hypothesis: "привет kubernetes"), 0)
        XCTAssertEqual(wordErrorRate(reference: "раз два три", hypothesis: "раз три"), 1.0 / 3.0)
        XCTAssertNil(wordErrorRate(reference: "…", hypothesis: "текст"))
    }
}
