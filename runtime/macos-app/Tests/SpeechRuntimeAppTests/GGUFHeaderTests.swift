import Foundation
import XCTest
@testable import SpeechRuntimeApp

/// Synthetic GGUF v3 headers exercise the header reader without real weights.
final class GGUFHeaderTests: XCTestCase {
    private func le(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }
    private func le(_ value: UInt64) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }
    private func ggufString(_ value: String) -> Data {
        le(UInt64(value.utf8.count)) + Data(value.utf8)
    }

    private func gguf(fileType: UInt32?, tensors: [(dimensions: UInt32, type: UInt32)]) -> Data {
        var data = Data("GGUF".utf8)
        data += le(UInt32(3)) // version
        data += le(UInt64(tensors.count))
        data += le(UInt64(fileType == nil ? 0 : 1))
        if let fileType {
            data += ggufString("general.file_type")
            data += le(UInt32(4)) // u32
            data += le(fileType)
        }
        for tensor in tensors {
            data += ggufString("tensor.weight")
            data += le(tensor.dimensions)
            for _ in 0..<tensor.dimensions { data += le(UInt64(1)) }
            data += le(tensor.type)
            data += le(UInt64(0)) // offset
        }
        return data
    }

    private func writeFile(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("gguf-header-tests-" + UUID().uuidString + ".gguf")
        try data.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testF16HistogramReadsAsF16() throws {
        let url = try writeFile(gguf(fileType: 1, tensors: [(1, 0), (1, 1)]))
        let info = try GGUFHeader.read(at: url)
        XCTAssertEqual(info.quantization, .f16)
        XCTAssertEqual(info.fileType, 1)
        XCTAssertEqual(info.tensorCount, 2)
    }

    func testQ80HistogramReadsAsQ8() throws {
        let url = try writeFile(gguf(fileType: 7, tensors: [(1, 0), (1, 8)]))
        let info = try GGUFHeader.read(at: url)
        XCTAssertEqual(info.quantization, .q8_0)
        XCTAssertEqual(info.fileType, 7)
        XCTAssertEqual(info.tensorCount, 2)
    }

    func testMixedHistogramReportsAllTypes() throws {
        let url = try writeFile(gguf(fileType: nil, tensors: [(1, 0), (1, 1), (1, 8)]))
        let info = try GGUFHeader.read(at: url)
        guard case let .mixed(other) = info.quantization else {
            return XCTFail("expected mixed, got \(info.quantization)")
        }
        XCTAssertTrue(other.contains("F32"), other)
        XCTAssertTrue(other.contains("F16"), other)
        XCTAssertTrue(other.contains("Q8_0"), other)
    }

    func testHistogramWithoutF16OrQ8IsUnknown() throws {
        let url = try writeFile(gguf(fileType: 0, tensors: [(1, 0), (1, 2)]))
        XCTAssertEqual(try GGUFHeader.read(at: url).quantization, .unknown)
    }

    func testBadMagicThrows() throws {
        var data = gguf(fileType: nil, tensors: [])
        data.replaceSubrange(0..<4, with: Data("NOPE".utf8))
        let url = try writeFile(data)
        XCTAssertThrowsError(try GGUFHeader.read(at: url))
    }

    func testTruncatedHeaderThrows() throws {
        let data = gguf(fileType: 7, tensors: [(1, 8)])
        let url = try writeFile(data.prefix(data.count - 8))
        XCTAssertThrowsError(try GGUFHeader.read(at: url))
    }

    func testEmptyFileThrows() throws {
        let url = try writeFile(Data())
        XCTAssertThrowsError(try GGUFHeader.read(at: url))
    }

    /// A crafted header whose metadata nests variable-size arrays multiplies the
    /// per-level element cap across depth. The reader must bound the total walk
    /// and reject quickly instead of parking the main thread.
    func testNestedMetadataArrayBombIsRejectedQuickly() throws {
        // array-of-arrays, three levels deep, each claiming the maximum element count:
        // 10^7 ^ 3 announced elements, far beyond any real file.
        func nestedArray(depth: Int) -> Data {
            le(UInt32(9)) + le(UInt32(depth > 0 ? 9 : 8)) + le(UInt64(10_000_000))
                + (depth > 0 ? nestedArray(depth: depth - 1) : Data())
        }
        var data = Data("GGUF".utf8)
        data += le(UInt32(3))
        data += le(UInt64(0)) // no tensors
        data += le(UInt64(1)) // one metadata key
        data += ggufString("general.tokenizer_array")
        data += nestedArray(depth: 2)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("GGUFHeaderTests-\(UUID()).gguf")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)

        let started = Date()
        XCTAssertThrowsError(try GGUFHeader.read(at: url))
        // The malformed payload is tiny; the walk must stop well before a second.
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0)
    }
}
