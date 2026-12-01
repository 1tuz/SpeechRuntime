import XCTest
@testable import SpeechRuntimeApp

/// Receipts only accept the pinned published Q8 asset: the old
/// "local-native-validated" acceptance classified any local file as ready.
/// The pure size/quantization classification is the boundary under test.
final class GigaamReceiptTests: XCTestCase {
    func testPublishedSizeWithQ8CountsAsPublished() {
        XCTAssertEqual(GigaamModelStore.kind(size: 277_161_120, quantization: .q8_0), .publishedQ8)
    }

    func testLegacyF16InstallIsLegacyNonQ8() {
        XCTAssertEqual(GigaamModelStore.kind(size: 494_351_520, quantization: .f16),
            .legacyNonQ8(size: 494_351_520, quantization: .f16))
    }

    func testPublishedSizeWithWrongQuantizationStaysLegacy() {
        XCTAssertEqual(GigaamModelStore.kind(size: 277_161_120, quantization: .unknown),
            .legacyNonQ8(size: 277_161_120, quantization: .unknown))
    }

    func testMixedQuantizationStaysLegacy() {
        XCTAssertEqual(GigaamModelStore.kind(size: 100, quantization: .mixed(other: "F32 × 1 + Q8_0 × 1")),
            .legacyNonQ8(size: 100, quantization: .mixed(other: "F32 × 1 + Q8_0 × 1")))
    }
}
