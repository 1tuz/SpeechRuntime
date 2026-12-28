import XCTest
@testable import SpeechRuntimeApp

final class ModelComparisonTests: XCTestCase {
    func testDraftCadenceAndBound() {
        var draft = DraftWindow()
        XCTAssertNil(draft.append(Array(repeating: 0, count: 32_000), busy: false))
        XCTAssertNil(draft.append(Array(repeating: 1, count: 159_999), busy: true))
        XCTAssertEqual(draft.append([1], busy: false)?.count, 128_000)
        XCTAssertNil(draft.append([1], busy: false))
    }

    func testControlPhrases() throws {
        XCTAssertEqual(missingTerms("C++, kubectl, 1.2", in: "C, kubectl 1.20"), ["C++", "1.2"])
        XCTAssertTrue(missingTerms("C++, kubectl get pods", in: "C++ kubectl get pods.").isEmpty)
        XCTAssertThrowsError(try PhraseCheck.parse("x"))
        XCTAssertEqual(try PhraseCheck.parse("куб\tKubernetes\n").first?.expected, "Kubernetes")
    }

    func testWordErrorRate() {
        XCTAssertEqual(wordErrorRate(reference: "Привет, Kubernetes!", hypothesis: "привет kubernetes"), 0)
        XCTAssertEqual(wordErrorRate(reference: "раз два три", hypothesis: "раз три"), 1.0 / 3.0)
        XCTAssertNil(wordErrorRate(reference: "…", hypothesis: "текст"))
    }
}
