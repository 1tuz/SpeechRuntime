#if os(macOS)
import Foundation

/// Quantization profile derived from the GGUF tensor type histogram.
enum GGUFQuantization: Equatable {
    case f16
    case q8_0
    case mixed(other: String)
    case unknown
}

/// Header facts that identify a GGUF file without reading any weights.
struct GGUFHeaderInfo: Equatable {
    let fileType: UInt32
    let quantization: GGUFQuantization
    let tensorCount: Int
}

/// Reads only the GGUF v3 header: magic, version, key-value metadata and
/// tensor descriptions. Weights are never touched; a 64 KB sequential buffer
/// keeps a typical walk under a few hundred kilobytes, and large metadata
/// arrays (tokenizer vocabularies) are seeked over instead of buffered.
enum GGUFHeader {
    private enum ParseError: Error { case badMagic, malformed, truncated }

    /// GGUF v3 metadata/tensor value types.
    private enum ValueType: UInt32 {
        case u8 = 0, i8 = 1, u16 = 2, i16 = 3, u32 = 4, i32 = 5, f32 = 6, bool = 7
        case string = 8, array = 9, u64 = 10, i64 = 11, f64 = 12

        /// Fixed byte width; strings and arrays are variable length.
        var byteWidth: Int? {
            switch self {
            case .u8, .i8, .bool: 1
            case .u16, .i16: 2
            case .u32, .i32, .f32: 4
            case .u64, .i64, .f64: 8
            case .string, .array: nil
            }
        }
    }

    private static let magic: [UInt8] = [0x47, 0x47, 0x55, 0x46] // "GGUF"

    static func read(at url: URL) throws -> GGUFHeaderInfo {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        handle.seek(toFileOffset: 0)
        var reader = Reader(handle: handle, fileSize: fileSize)
        do {
            guard try reader.raw(4).elementsEqual(magic) else { throw ParseError.badMagic }
            let version = try reader.u32()
            let tensorCount = try reader.u64()
            let metadataCount = try reader.u64()
            guard version >= 1, tensorCount <= 1_000_000, metadataCount <= 1_000_000 else {
                throw ParseError.malformed
            }
            var fileType: UInt32 = 0
            var typeCounts: [UInt32: Int] = [:]
            for _ in 0..<metadataCount {
                let key = try reader.string()
                guard let valueType = ValueType(rawValue: try reader.u32()) else { throw ParseError.malformed }
                if key == "general.file_type", valueType.byteWidth != nil {
                    fileType = try reader.scalar(valueType)
                } else {
                    try reader.skip(valueType)
                }
            }
            for _ in 0..<tensorCount {
                _ = try reader.string() // tensor name
                let dimensions = try reader.u32()
                guard dimensions <= 8 else { throw ParseError.malformed }
                for _ in 0..<dimensions { _ = try reader.u64() }
                let type = try reader.u32()
                _ = try reader.u64() // tensor data offset
                typeCounts[type, default: 0] += 1
            }
            return GGUFHeaderInfo(fileType: fileType,
                quantization: quantization(typeCounts: typeCounts), tensorCount: Int(tensorCount))
        } catch is ParseError {
            throw AppFailure(L("asr.gigaam.header"))
        }
    }

    /// Q8_0 without any F16 tensor is the published quantization; F16 without
    /// Q8_0 is a half-precision export; both together (or exotic types beside
    /// them) are mixed. Files with neither are unclassified.
    static func quantization(typeCounts: [UInt32: Int]) -> GGUFQuantization {
        let f16 = typeCounts[1] ?? 0
        let q8_0 = typeCounts[8] ?? 0
        if f16 == 0 && q8_0 == 0 { return .unknown }
        if q8_0 > 0 && f16 == 0 { return .q8_0 }
        if f16 > 0 && q8_0 == 0 { return .f16 }
        let description = typeCounts.keys.sorted()
            .map { "\(typeName($0)) × \(typeCounts[$0] ?? 0)" }.joined(separator: " + ")
        return .mixed(other: description)
    }

    private static func typeName(_ type: UInt32) -> String {
        switch type {
        case 0: "F32"
        case 1: "F16"
        case 8: "Q8_0"
        default: "GGUF \(type)"
        }
    }

    /// Sequential buffered reader over the header region only.
    private struct Reader {
        private let handle: FileHandle
        private let fileSize: UInt64
        private var buffer: [UInt8] = []
        private var position = 0
        private var bufferStart: UInt64 = 0 // absolute file offset of buffer[0]
        /// Running total of variable-size elements skipped in metadata arrays.
        private var skippedElements = 0
        private let capacity = 64 * 1024

        init(handle: FileHandle, fileSize: UInt64) {
            self.handle = handle
            self.fileSize = fileSize
        }

        private var absolutePosition: UInt64 { bufferStart + UInt64(position) }

        /// Guarantees `count` bytes in the buffer at `position`; false at EOF.
        private mutating func ensure(_ count: Int) throws -> Bool {
            if position + count <= buffer.count { return true }
            bufferStart += UInt64(position)
            buffer = Array(buffer[position...])
            position = 0
            while buffer.count < count {
                guard let chunk = try handle.read(upToCount: max(capacity, count - buffer.count)),
                      !chunk.isEmpty else { return false }
                buffer.append(contentsOf: chunk)
            }
            return true
        }

        fileprivate mutating func raw(_ count: Int) throws -> [UInt8] {
            guard try ensure(count) else { throw ParseError.truncated }
            defer { position += count }
            return Array(buffer[position..<position + count])
        }

        fileprivate mutating func u32() throws -> UInt32 {
            let bytes = try raw(4)
            return UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
        }

        fileprivate mutating func u64() throws -> UInt64 {
            let bytes = try raw(8)
            var value: UInt64 = 0
            for (index, byte) in bytes.enumerated() { value |= UInt64(byte) << (8 * UInt64(index)) }
            return value
        }

        /// Metadata keys and tensor names are small; oversized strings are rejected.
        fileprivate mutating func string() throws -> String {
            let length = try u64()
            guard length <= 1 << 22 else { throw ParseError.malformed }
            return String(decoding: try raw(Int(length)), as: UTF8.self)
        }

        /// Small skips stay buffered; large spans jump the file offset directly
        /// so metadata arrays never enter memory. Skips past EOF are truncation.
        fileprivate mutating func skip(_ count: UInt64) throws {
            let buffered = UInt64(buffer.count - position)
            if count <= buffered {
                position += Int(count)
                return
            }
            let target = absolutePosition + count
            guard target <= fileSize else { throw ParseError.truncated }
            buffer.removeAll(keepingCapacity: true)
            position = 0
            bufferStart = target
            handle.seek(toFileOffset: target)
        }

        /// Bound on the total number of nested elements walked while skipping a
        /// metadata array. Real files nest at most two levels with a few thousand
        /// entries; the cap stops a crafted file from multiplying the per-level
        /// limit across depth and parking the main thread.
        private static let maximumSkippedElements = 1_000_000

        fileprivate mutating func skip(_ valueType: ValueType, depth: Int = 0) throws {
            if let width = valueType.byteWidth { return try skip(UInt64(width)) }
            switch valueType {
            case .string:
                try skip(try u64())
            case .array:
                guard depth < 8 else { throw ParseError.malformed }
                guard let element = ValueType(rawValue: try u32()) else { throw ParseError.malformed }
                let count = try u64()
                if let width = element.byteWidth {
                    guard count <= (fileSize - absolutePosition) / UInt64(width) else { throw ParseError.truncated }
                    try skip(count &* UInt64(width))
                } else {
                    guard count <= 10_000_000 else { throw ParseError.malformed }
                    skippedElements += Int(clamping: count)
                    guard skippedElements <= Self.maximumSkippedElements else { throw ParseError.malformed }
                    for _ in 0..<count { try skip(element, depth: depth + 1) }
                }
            default:
                throw ParseError.malformed
            }
        }

        /// Fixed-width value read for `general.file_type`; numeric in practice.
        fileprivate mutating func scalar(_ valueType: ValueType) throws -> UInt32 {
            let bytes = try raw(valueType.byteWidth ?? 0)
            var value: UInt64 = 0
            for (index, byte) in bytes.enumerated() { value |= UInt64(byte) << (8 * UInt64(index)) }
            switch valueType {
            case .f32, .f64: return 0 // float file types are not part of the format
            default: return UInt32(truncatingIfNeeded: value)
            }
        }
    }
}
#endif
