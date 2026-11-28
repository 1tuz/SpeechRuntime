import Foundation

public enum PcmCodecError: Error, Equatable, CustomStringConvertible {
    case invalidBase64
    case invalidLength(Int)
    case nonFiniteSample

    public var description: String {
        switch self {
        case .invalidBase64:
            return "pcm is not valid base64"
        case .invalidLength(let count):
            return "pcm byte length (\(count)) is not a multiple of 4"
        case .nonFiniteSample:
            return "audio contains non-finite PCM samples"
        }
    }
}

/// Base64 <--> little-endian float32 PCM for the wire protocol.
public enum PcmCodec {

    /// Decode base64 into 16 kHz mono float32 samples. The decoded byte
    /// length must be a multiple of 4 and every sample must be finite.
    public static func decode(_ base64: String) throws -> [Float] {
        guard let data = Data(base64Encoded: base64) else {
            throw PcmCodecError.invalidBase64
        }
        guard data.count % MemoryLayout<Float>.size == 0 else {
            throw PcmCodecError.invalidLength(data.count)
        }
        var samples = [Float](repeating: 0, count: data.count / MemoryLayout<Float>.size)
        data.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
            samples.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
                destination.copyBytes(from: source)
            }
        }
        // The package targets only little-endian darwin hosts, so a bitwise
        // copy interprets the bytes as f32le directly.
        guard samples.allSatisfy({ $0.isFinite }) else {
            throw PcmCodecError.nonFiniteSample
        }
        return samples
    }

    /// Encode float32 samples as base64 f32le. Empty input yields "".
    public static func encode(_ samples: [Float]) -> String {
        var data = Data(count: samples.count * MemoryLayout<Float>.size)
        data.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
            samples.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                destination.copyBytes(from: source)
            }
        }
        return data.base64EncodedString()
    }
}
