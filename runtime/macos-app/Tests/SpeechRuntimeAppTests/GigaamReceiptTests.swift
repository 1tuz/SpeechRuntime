import XCTest
import RuntimeUIModel
@testable import SpeechRuntimeApp

/// Receipts only accept the pinned published Q8 asset: the old
/// "local-native-validated" acceptance classified any local file as ready.
/// The pure size/quantization classification is the boundary under test.
final class GigaamReceiptTests: XCTestCase {
    func testPublishedQ8ModelMixedHistogramCountsAsPublished() {
        XCTAssertEqual(GigaamModelStore.kind(size: 277_161_120, quantization: .q8_0), .publishedQ8)
    }

    func testWrongPublishedHistogramStaysUnverified() {
        XCTAssertEqual(GigaamModelStore.kind(size: 273_724_832,
            quantization: .mixed(other: "F32 × 394 + F16 × 31 + Q8_0 × 135")),
            .legacyNonQ8(size: 273_724_832,
                         quantization: .mixed(other: "F32 × 394 + F16 × 31 + Q8_0 × 135")))
    }

    func testGigaamV3F16RemainsUnverified() {
        XCTAssertEqual(GigaamModelStore.kind(size: 452_381_408, quantization: .f16),
            .legacyNonQ8(size: 452_381_408, quantization: .f16))
    }

    func testPublishedSizeWithWrongQuantizationStaysLegacy() {
        XCTAssertEqual(GigaamModelStore.kind(size: 277_161_120, quantization: .unknown),
            .legacyNonQ8(size: 277_161_120, quantization: .unknown))
    }

    func testMixedQuantizationStaysLegacy() {
        XCTAssertEqual(GigaamModelStore.kind(size: 100, quantization: .mixed(other: "F32 × 1 + Q8_0 × 1")),
            .legacyNonQ8(size: 100, quantization: .mixed(other: "F32 × 1 + Q8_0 × 1")))
    }

    func testInstallingGigaamMigratesOnlyKnownManagedDefaults() {
        XCTAssertEqual(AppPaths.defaultModelAfterGigaamInstall(nil), GigaamModelSpec.id)
        XCTAssertEqual(AppPaths.defaultModelAfterGigaamInstall("parakeet-ultra"), GigaamModelSpec.id)
        XCTAssertEqual(AppPaths.defaultModelAfterGigaamInstall("gigaam-v4-rnnt"), GigaamModelSpec.id)
        XCTAssertEqual(AppPaths.defaultModelAfterGigaamInstall("gigaam"), GigaamModelSpec.id)
        XCTAssertEqual(AppPaths.defaultModelAfterGigaamInstall("custom-model"), "custom-model")
    }
}
