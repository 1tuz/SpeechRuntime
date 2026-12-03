import AVFoundation
import Foundation

/// Converts client audio to the runtime's canonical mono float32 16 kHz stream.
/// Keep one instance for the lifetime of a stream so AVAudioConverter can retain
/// its resampling filter state across input buffers. This mutable converter is
/// not thread-safe: callers must serialize append/finish and keep instances scoped
/// to one independent stream.
public final class AudioNormalizer {
    public static let outputSampleRate: Double = 16_000
    /// One-shot audio is bounded before decoding/conversion allocations. Streaming
    /// callers use small buffers and keep one normalizer per source track.
    static let maximumCanonicalFrames = 9_600_000 // 10 minutes at 16 kHz
    static let maximumDecodedFloatBytes = 64 * 1024 * 1024

    static func preflight(frameCount: Int, sampleRate: Double, channels: UInt32) throws -> Int {
        guard frameCount >= 0, sampleRate.isFinite, sampleRate >= 1_000, sampleRate <= 384_000,
              channels > 0, channels <= 32 else {
            throw RuntimeError.message("invalid audio format")
        }
        let canonical = ceil(Double(frameCount) * outputSampleRate / sampleRate)
        guard canonical.isFinite, canonical >= 0, canonical <= Double(maximumCanonicalFrames) else {
            throw ResourceLimitError("audio exceeds the 10-minute request limit; split it into smaller requests", status: 413, retryAfter: nil)
        }
        let (scalarCount, overflow) = frameCount.multipliedReportingOverflow(by: Int(channels))
        let (decodedBytes, byteOverflow) = scalarCount.multipliedReportingOverflow(by: MemoryLayout<Float>.size)
        guard !overflow, !byteOverflow, decodedBytes <= maximumDecodedFloatBytes else {
            throw ResourceLimitError("decoded audio exceeds the 64 MiB request limit; split it into smaller requests", status: 413, retryAfter: nil)
        }
        return Int(canonical)
    }

    public let inputFormat: AVAudioFormat
    public let outputFormat: AVAudioFormat

    private let converter: AVAudioConverter?
    private var ended = false

    public init(inputFormat: AVAudioFormat, outputSampleRate: Double = outputSampleRate, inputChannel: Int? = nil) throws {
        guard inputFormat.sampleRate.isFinite, inputFormat.sampleRate >= 1_000, inputFormat.sampleRate <= 384_000,
              inputFormat.channelCount > 0, inputFormat.channelCount <= 32,
              outputSampleRate.isFinite, outputSampleRate >= 1_000, outputSampleRate <= 384_000 else {
            throw RuntimeError.message("invalid audio format")
        }
        guard let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: outputSampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw RuntimeError.message("could not create canonical audio format")
        }
        if let inputChannel, inputChannel < 0 || inputChannel >= Int(inputFormat.channelCount) {
            throw RuntimeError.message("invalid input channel")
        }

        self.inputFormat = inputFormat
        self.outputFormat = outputFormat
        if Self.isCompatible(inputFormat, with: outputFormat) {
            converter = nil
        } else if let created = AVAudioConverter(from: inputFormat, to: outputFormat) {
            converter = created
            if let inputChannel {
                created.downmix = false
                created.channelMap = [NSNumber(value: inputChannel)]
            } else {
                created.downmix = true
            }
        } else {
            throw RuntimeError.message("unsupported audio format: \(inputFormat)")
        }
    }

    /// Normalize one buffer. For a stream, call `append` for each buffer and
    /// `finish` exactly once when the stream ends.
    public static func normalize(_ input: AVAudioPCMBuffer, outputSampleRate: Double = outputSampleRate) throws -> [Float] {
        let normalizer = try AudioNormalizer(inputFormat: input.format, outputSampleRate: outputSampleRate)
        return try normalizer.append(input) + normalizer.finish()
    }

    /// Converts one input buffer while retaining converter state for subsequent
    /// buffers with the same format.
    public func append(_ input: AVAudioPCMBuffer) throws -> [Float] {
        guard !ended else { throw RuntimeError.message("audio normalizer is finished") }
        guard input.format.isEqual(inputFormat) else {
            throw RuntimeError.message("audio format changed during a stream")
        }
        guard input.frameLength > 0 else { return [] }

        if converter == nil {
            guard let channel = input.floatChannelData?[0] else {
                throw RuntimeError.message("compatible audio buffer has no float samples")
            }
            return Self.finiteSamples(UnsafeBufferPointer(start: channel, count: Int(input.frameLength)))
        }

        return try convert(input, endOfStream: false)
    }

    /// Flushes any delayed samples from the resampler.
    public func finish() throws -> [Float] {
        guard !ended else { return [] }
        ended = true
        guard converter != nil else { return [] }
        return try convert(nil, endOfStream: true)
    }

    private func convert(_ input: AVAudioPCMBuffer?, endOfStream: Bool) throws -> [Float] {
        guard let converter else { return [] }
        let inputFrames = Double(input?.frameLength ?? 0)
        let ratio = outputFormat.sampleRate / inputFormat.sampleRate
        let estimatedFrames = ceil(inputFrames * ratio) + 512
        guard estimatedFrames.isFinite, estimatedFrames <= Double(UInt32.max) else {
            throw RuntimeError.message("audio buffer is too large")
        }
        let estimate = Int(estimatedFrames)
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(max(estimate, 512))) else {
            throw RuntimeError.message("could not allocate normalized audio buffer")
        }

        var providedInput = false
        var conversionError: NSError?
        var result: [Float] = []
        var status: AVAudioConverterOutputStatus
        var madeProgress = false
        repeat {
            let inputWasProvided = providedInput
            output.frameLength = 0
            conversionError = nil
            status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
                if !providedInput, let input {
                    providedInput = true
                    inputStatus.pointee = .haveData
                    return input
                }
                inputStatus.pointee = endOfStream ? .endOfStream : .noDataNow
                return nil
            }
            if status == .error {
                throw conversionError ?? RuntimeError.message("audio conversion failed")
            }
            let produced = Int(output.frameLength)
            if produced > 0 {
                result += try Self.samples(from: output)
                madeProgress = true
            }
            if !inputWasProvided, providedInput {
                madeProgress = true
            }
            if !endOfStream, status == .inputRanDry, providedInput { break }
            if endOfStream, status == .endOfStream { break }
            guard madeProgress else {
                throw RuntimeError.message("audio converter stopped before draining input")
            }
            madeProgress = false
        } while true
        return result
    }

    private static func samples(from buffer: AVAudioPCMBuffer) throws -> [Float] {
        guard let channel = buffer.floatChannelData?[0] else {
            throw RuntimeError.message("audio converter returned an unexpected sample format")
        }
        return finiteSamples(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    private static func finiteSamples(_ buffer: UnsafeBufferPointer<Float>) -> [Float] {
        buffer.map { $0.isFinite ? $0 : 0 }
    }

    private static func isCompatible(_ input: AVAudioFormat, with output: AVAudioFormat) -> Bool {
        input.sampleRate == output.sampleRate
            && input.channelCount == 1
            && input.commonFormat == .pcmFormatFloat32
            && !input.isInterleaved
    }
}
