import Foundation
import AVFAudio

/// Decodes WAV files or raw 16 kHz mono samples. Multipart transcription callers may explicitly
/// resample WAV after decoding; raw samples keep the declared 16 kHz contract.
public enum Audio {
    public static let sampleRate: Double = 16_000

    public struct Decoded {
        public var samples: [Float]
        public var sampleRate: Double
    }

    public static func decode(body: Data, rawFormat: String?) throws -> Decoded {
        if body.count >= 12, body.prefix(4) == Data("RIFF".utf8), body[8..<12] == Data("WAVE".utf8) {
            return try decodeWAV(body)
        }
        if rawFormat == nil {
            let hasMP3Header = body.starts(with: Data("ID3".utf8)) ||
                (body.count >= 2 && body[0] == 0xFF && (body[1] & 0xE0) == 0xE0)
            if hasMP3Header {
                throw RuntimeError.message("MP3 audio is not supported; send a PCM WAV file or raw 16 kHz samples")
            }
        }
        guard let rawFormat else {
            throw RuntimeError.message("audio is not a supported WAV file; send PCM WAV or raw samples with X-Sample-Format: s16le|f32le")
        }
        switch rawFormat {
        case "f32le":
            guard body.count % 4 == 0 else { throw RuntimeError.message("f32le body is not a multiple of 4 bytes") }
            var samples = [Float](repeating: 0, count: body.count / 4)
            _ = samples.withUnsafeMutableBytes { body.copyBytes(to: $0) }
            return Decoded(samples: samples, sampleRate: sampleRate)
        case "s16le":
            guard body.count % 2 == 0 else { throw RuntimeError.message("s16le body is not a multiple of 2 bytes") }
            var samples = [Float](repeating: 0, count: body.count / 2)
            body.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                for i in 0..<samples.count {
                    let value = raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                    samples[i] = Float(Int16(littleEndian: value)) / 32_768
                }
            }
            return Decoded(samples: samples, sampleRate: sampleRate)
        default:
            throw RuntimeError.message("unknown X-Sample-Format \(rawFormat); use s16le or f32le")
        }
    }

    public static func decodeWAV(_ data: Data) throws -> Decoded {
        guard data.count > 44 else { throw RuntimeError.message("WAV file is too short") }
        var offset = 12
        var format: UInt16 = 0
        var channels: UInt16 = 1
        var rate: UInt32 = 0
        var bits: UInt16 = 16
        var payload: Data?

        while offset + 8 <= data.count {
            let id = data[offset..<offset + 4]
            var size = Int(data.u32(offset + 4))
            offset += 8
            let end = min(offset + size, data.count)
            if id == Data("fmt ".utf8), size >= 16, offset + 16 <= data.count {
                format = data.u16(offset)
                channels = data.u16(offset + 2)
                rate = data.u32(offset + 4)
                bits = data.u16(offset + 14)
                if format == 0xFFFE, offset + 26 <= data.count {
                    format = data.u16(offset + 24)
                }
            } else if id == Data("data".utf8) {
                payload = data[offset..<end]
            }
            size += size % 2
            offset += size
        }
        guard let payload else { throw RuntimeError.message("WAV file has no data chunk") }
        guard channels >= 1 else { throw RuntimeError.message("WAV file has no channels") }

        var samples: [Float] = []
        if format == 1 && bits == 16 {
            let frameBytes = Int(channels) * 2
            let frames = payload.count / frameBytes
            samples.reserveCapacity(frames)
            payload.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                for frame in 0..<frames {
                    var sum: Float = 0
                    for channel in 0..<Int(channels) {
                        let value = raw.loadUnaligned(fromByteOffset: frame * frameBytes + channel * 2, as: Int16.self)
                        sum += Float(Int16(littleEndian: value)) / 32_768
                    }
                    samples.append(sum / Float(channels))
                }
            }
        } else if format == 3 && bits == 32 {
            let frameBytes = Int(channels) * 4
            let frames = payload.count / frameBytes
            samples.reserveCapacity(frames)
            payload.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                for frame in 0..<frames {
                    var sum: Float = 0
                    for channel in 0..<Int(channels) {
                        let bits32 = raw.loadUnaligned(fromByteOffset: frame * frameBytes + channel * 4, as: UInt32.self)
                        sum += Float(bitPattern: UInt32(littleEndian: bits32))
                    }
                    samples.append(sum / Float(channels))
                }
            }
        } else {
            throw RuntimeError.message("unsupported WAV encoding: format \(format), \(bits) bits; convert to 16-bit PCM or float32")
        }
        return Decoded(samples: samples, sampleRate: Double(rate))
    }

    /// Resamples decoded mono audio with Apple's system converter. This is used
    /// for multipart uploads from clients that send WAV at the device rate.
    public static func resample(_ samples: [Float], from sourceRate: Double, to targetRate: Double) throws -> [Float] {
        guard sourceRate.isFinite, targetRate.isFinite, sourceRate > 0, targetRate > 0 else {
            throw RuntimeError.message("invalid audio sample rate")
        }
        guard !samples.isEmpty else { return [] }
        guard abs(sourceRate - targetRate) > 1 else { return samples }
        guard let inputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sourceRate,
                                              channels: 1, interleaved: false),
              let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetRate,
                                               channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw RuntimeError.message("could not create audio sample-rate converter")
        }
        guard samples.count <= Int(UInt32.max) else { throw RuntimeError.message("audio is too long to resample") }
        let inputCapacity = AVAudioFrameCount(samples.count)
        guard let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: inputCapacity),
              let inputChannel = input.floatChannelData?.pointee else {
            throw RuntimeError.message("could not allocate audio conversion buffer")
        }
        input.frameLength = inputCapacity
        samples.withUnsafeBufferPointer { source in
            inputChannel.update(from: source.baseAddress!, count: samples.count)
        }
        let estimated = ceil(Double(samples.count) * targetRate / sourceRate) + 4096
        guard estimated <= Double(UInt32.max),
              let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(estimated)) else {
            throw RuntimeError.message("audio is too long to resample")
        }
        var suppliedInput = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            guard !suppliedInput else {
                inputStatus.pointee = .endOfStream
                return nil
            }
            suppliedInput = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, conversionError == nil, let outputChannel = output.floatChannelData?.pointee else {
            throw RuntimeError.message("audio sample-rate conversion failed: \(conversionError?.localizedDescription ?? "unknown error")")
        }
        return Array(UnsafeBufferPointer(start: outputChannel, count: Int(output.frameLength)))
    }

    /// Canonical 44-byte RIFF/WAVE header around 16-bit little-endian mono PCM.
    /// Samples are clamped to [-1, 1] before the 32_767 scaling, so an
    /// out-of-range float never wraps into the opposite polarity.
    public static func wav16(samples: [Float], sampleRate: Int) -> Data {
        var pcm = Data()
        pcm.reserveCapacity(samples.count * 2)
        for sample in samples {
            let clamped = sample < -1 ? Float(-1) : (sample > 1 ? Float(1) : sample)
            let value = Int16((clamped * 32_767).rounded())
            withUnsafeBytes(of: value.littleEndian) { pcm.append(contentsOf: $0) }
        }
        var wav = Data()
        let total = 36 + pcm.count
        func append(_ text: String) { wav.append(contentsOf: Array(text.utf8)) }
        func appendU16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        func appendU32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        append("RIFF"); appendU32(UInt32(total)); append("WAVE")
        append("fmt "); appendU32(16); appendU16(1); appendU16(1)
        appendU32(UInt32(sampleRate)); appendU32(UInt32(sampleRate * 2)); appendU16(2); appendU16(16)
        append("data"); appendU32(UInt32(pcm.count))
        wav.append(pcm)
        return wav
    }

    /// Base64 of little-endian float32 samples: the wire form of enhancement output.
    public static func encodeF32LE(_ samples: [Float]) -> String {
        var data = Data(capacity: samples.count * 4)
        for sample in samples {
            var bits = sample.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }
        return data.base64EncodedString()
    }
}

extension Data {
    func u16(_ offset: Int) -> UInt16 {
        let start = index(startIndex, offsetBy: offset)
        return withUnsafeBytes { $0.loadUnaligned(fromByteOffset: start, as: UInt16.self) }.littleEndian
    }

    func u32(_ offset: Int) -> UInt32 {
        let start = index(startIndex, offsetBy: offset)
        return withUnsafeBytes { $0.loadUnaligned(fromByteOffset: start, as: UInt32.self) }.littleEndian
    }

}
