import AVFoundation
import Foundation
import AVFAudio

/// Audio wire decoding and the runtime's canonical audio representation.
/// Container metadata is authoritative; raw PCM keeps the old 16 kHz mono defaults
/// and accepts optional rate/channel headers for newer clients.
public enum Audio {
    public static let sampleRate: Double = 16_000

    public struct Decoded {
        public var samples: [Float]
        /// The rate of `samples`. `decode` preserves the input rate; `normalize`
        /// always returns the canonical 16 kHz rate.
        public var sampleRate: Double
    }

    public static func decode(
        body: Data,
        rawFormat: String?,
        sampleRate: Double? = nil,
        channelCount: UInt32? = nil
    ) throws -> Decoded {
        let buffer = try decodeBuffer(body: body, rawFormat: rawFormat, sampleRate: sampleRate, channelCount: channelCount)
        return try decodedMono(buffer)
    }

    /// Decodes supported WAV PCM or raw PCM into planar float32 while preserving
    /// the input sample rate and channel count for conversion by AudioNormalizer.
    public static func decodeBuffer(
        body: Data,
        rawFormat: String?,
        sampleRate: Double? = nil,
        channelCount: UInt32? = nil
    ) throws -> AVAudioPCMBuffer {
        if isWAV(body) { return try decodeWAVBuffer(body) }
        guard let rawFormat else {
            if Self.hasMP3Header(body) {
                throw RuntimeError.message("MP3 audio is not supported; send a PCM WAV file or raw samples with X-Sample-Format: s16le|f32le")
            }
            throw RuntimeError.message("body is not a WAV file; send raw samples with X-Sample-Format: s16le|f32le")
        }
        let rate = sampleRate ?? Audio.sampleRate
        let channels = channelCount ?? 1
        try validate(rate: rate, channels: channels)

        let bytesPerSample: Int
        switch rawFormat {
        case "f32le": bytesPerSample = 4
        case "s16le": bytesPerSample = 2
        default: throw RuntimeError.message("unknown X-Sample-Format \(rawFormat); use s16le or f32le")
        }
        let frameBytes = Int(channels) * bytesPerSample
        guard body.count % frameBytes == 0 else {
            throw RuntimeError.message("raw audio body is not aligned to a complete sample frame")
        }
        let frames = body.count / frameBytes
        _ = try AudioNormalizer.preflight(frameCount: frames, sampleRate: rate, channels: channels)
        let buffer = try makeBuffer(rate: rate, channels: channels, frames: frames)
        body.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for frame in 0..<frames {
                for channel in 0..<Int(channels) {
                    let offset = frame * frameBytes + channel * bytesPerSample
                    let sample: Float
                    if rawFormat == "s16le" {
                        let value = Int16(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: Int16.self))
                        sample = Float(value) / 32_768
                    } else {
                        let bits = UInt32(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                        sample = Float(bitPattern: bits)
                    }
                    buffer.floatChannelData![channel][frame] = sample.isFinite ? sample : 0
                }
            }
        }
        return buffer
    }

    /// Decodes then normalizes a complete input to mono float32 at 16 kHz.
    public static func normalize(
        body: Data,
        rawFormat: String?,
        sampleRate: Double? = nil,
        channelCount: UInt32? = nil
    ) throws -> Decoded {
        let buffer = try decodeBuffer(body: body, rawFormat: rawFormat, sampleRate: sampleRate, channelCount: channelCount)
        return Decoded(samples: try AudioNormalizer.normalize(buffer), sampleRate: Audio.sampleRate)
    }

    public static func decodeWAV(_ data: Data) throws -> Decoded {
        try decodedMono(decodeWAVBuffer(data))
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
    /// Samples are clamped to [-1, 1] before scaling, so out-of-range floats do
    /// not wrap into the opposite polarity.
    public static func wav16(samples: [Float], sampleRate: Int) -> Data {
        var pcm = Data()
        pcm.reserveCapacity(samples.count * 2)
        for sample in samples {
            let finite = sample.isFinite ? sample : 0
            let clamped = finite < -1 ? Float(-1) : (finite > 1 ? Float(1) : finite)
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
            var bits = (sample.isFinite ? sample : 0).bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }
        return data.base64EncodedString()
    }

    static func isWAV(_ data: Data) -> Bool {
        data.count >= 12 && data.prefix(4) == Data("RIFF".utf8) && data[8..<12] == Data("WAVE".utf8)
    }

    private static func hasMP3Header(_ body: Data) -> Bool {
        body.starts(with: Data("ID3".utf8)) ||
            (body.count >= 2 && body[0] == 0xFF && (body[1] & 0xE0) == 0xE0)
    }

    private static func decodeWAVBuffer(_ data: Data) throws -> AVAudioPCMBuffer {
        guard isWAV(data) else { throw RuntimeError.message("body is not a RIFF/WAVE file") }
        var offset = 12
        var encoding: UInt16?
        var channels: UInt16?
        var rate: UInt32?
        var byteRate: UInt32?
        var bits: UInt16?
        var blockAlign: UInt16?
        var payload: Range<Int>?

        while offset + 8 <= data.count {
            let id = data[offset..<offset + 4]
            let chunkSize = Int(data.u32(offset + 4))
            offset += 8
            guard chunkSize >= 0, chunkSize <= data.count - offset else {
                throw RuntimeError.message("WAV chunk extends beyond the input")
            }
            if id == Data("fmt ".utf8) {
                guard chunkSize >= 16 else { throw RuntimeError.message("WAV format chunk is too short") }
                var code = data.u16(offset)
                channels = data.u16(offset + 2)
                rate = data.u32(offset + 4)
                byteRate = data.u32(offset + 8)
                blockAlign = data.u16(offset + 12)
                bits = data.u16(offset + 14)
                if code == 0xFFFE {
                    guard chunkSize >= 40 else { throw RuntimeError.message("WAV extensible format chunk is too short") }
                    code = data.u16(offset + 24)
                }
                encoding = code
            } else if id == Data("data".utf8) {
                payload = offset..<(offset + chunkSize)
            }
            offset += chunkSize + (chunkSize % 2)
        }

        guard let encoding, let channels, let rate, let byteRate, let bits, let blockAlign, let payload else {
            throw RuntimeError.message("WAV file is missing format or data metadata")
        }
        guard rate > 0 else { throw RuntimeError.message("WAV sample rate must be positive") }
        try validate(rate: Double(rate), channels: UInt32(channels))
        let isIntegerPCM = encoding == 1 && [8, 16, 24, 32].contains(bits)
        let isFloatPCM = encoding == 3 && [32, 64].contains(bits)
        guard isIntegerPCM || isFloatPCM else {
            throw RuntimeError.message("unsupported WAV encoding: format \(encoding), \(bits) bits")
        }
        let bytesPerSample = Int(bits) / 8
        let expectedBlockAlign = Int(channels) * bytesPerSample
        guard blockAlign > 0, Int(blockAlign) == expectedBlockAlign,
              payload.count % Int(blockAlign) == 0 else {
            throw RuntimeError.message("WAV data is not aligned to its declared sample format")
        }
        guard UInt64(rate) * UInt64(blockAlign) == UInt64(byteRate) else {
            throw RuntimeError.message("WAV byte rate does not match its sample format")
        }

        let frames = payload.count / Int(blockAlign)
        _ = try AudioNormalizer.preflight(frameCount: frames, sampleRate: Double(rate), channels: UInt32(channels))
        let buffer = try makeBuffer(rate: Double(rate), channels: UInt32(channels), frames: frames)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for frame in 0..<frames {
                for channel in 0..<Int(channels) {
                    let start = payload.lowerBound + frame * Int(blockAlign) + channel * bytesPerSample
                    var value: Float
                    if encoding == 3, bits == 32 {
                        let word = UInt32(littleEndian: base.loadUnaligned(fromByteOffset: start, as: UInt32.self))
                        value = Float(bitPattern: word)
                    } else if encoding == 3 {
                        let word = UInt64(littleEndian: base.loadUnaligned(fromByteOffset: start, as: UInt64.self))
                        value = Float(Double(bitPattern: word))
                    } else {
                        value = decodeInteger(base: base, offset: start, bits: Int(bits))
                    }
                    if !value.isFinite { value = 0 }
                    buffer.floatChannelData![channel][frame] = value
                }
            }
        }
        return buffer
    }

    private static func decodeInteger(base: UnsafeRawPointer, offset: Int, bits: Int) -> Float {
        if bits == 8 {
            return (Float(base.load(fromByteOffset: offset, as: UInt8.self)) - 128) / 128
        }
        var value: Int64 = 0
        for index in 0..<(bits / 8) {
            value |= Int64(base.load(fromByteOffset: offset + index, as: UInt8.self)) << (index * 8)
        }
        let signBit = Int64(1) << (bits - 1)
        if value & signBit != 0 { value -= Int64(1) << bits }
        return Float(Double(value) / Double(signBit))
    }

    private static func makeBuffer(rate: Double, channels: UInt32, frames: Int) throws -> AVAudioPCMBuffer {
        guard frames <= Int(UInt32.max),
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: channels, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else {
            throw RuntimeError.message("could not allocate decoded audio buffer")
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        return buffer
    }

    private static func validate(rate: Double, channels: UInt32) throws {
        guard rate.isFinite, rate >= 1_000, rate <= 384_000 else {
            throw RuntimeError.message("audio sample rate must be between 1000 and 384000 Hz")
        }
        guard channels >= 1, channels <= 32 else {
            throw RuntimeError.message("audio channel count must be between 1 and 32")
        }
    }

    private static func decodedMono(_ buffer: AVAudioPCMBuffer) throws -> Decoded {
        guard let channelData = buffer.floatChannelData else {
            throw RuntimeError.message("decoded audio has no float samples")
        }
        let count = Int(buffer.frameLength)
        var samples = [Float](repeating: 0, count: count)
        let channels = Int(buffer.format.channelCount)
        for frame in 0..<count {
            var sum: Float = 0
            for channel in 0..<channels { sum += channelData[channel][frame] }
            samples[frame] = sum / Float(channels)
        }
        return Decoded(samples: samples, sampleRate: buffer.format.sampleRate)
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
