import AVFoundation
import XCTest
@testable import SpeechRuntimeCore

final class AudioNormalizerTests: XCTestCase {
    func testExplicitChannelZeroPreservesVoiceInsteadOfDownmix() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false))
        let input = try stereoBuffer(format: format, left: [Float](repeating: 0.5, count: 480), right: [Float](repeating: -0.5, count: 480))
        let normalizer = try AudioNormalizer(inputFormat: format, inputChannel: 0)
        let output = try normalizer.append(input) + normalizer.finish()
        XCTAssertGreaterThan(output.map { abs($0) }.max() ?? 0, 0.3)
    }
    func testPreflightBoundsCanonicalDurationAndDecodedFloatExpansion() throws {
        XCTAssertEqual(try AudioNormalizer.preflight(frameCount: 9_600_000, sampleRate: 16_000, channels: 1), 9_600_000)
        XCTAssertThrowsError(try AudioNormalizer.preflight(frameCount: 9_600_001, sampleRate: 16_000, channels: 1)) { error in
            XCTAssertEqual((error as? ResourceLimitError)?.status, 413)
            XCTAssertNil((error as? ResourceLimitError)?.retryAfter)
        }
        // 128 MiB of 1 kHz 8-bit mono PCM decodes to a stream longer than ten hours.
        XCTAssertThrowsError(try AudioNormalizer.preflight(frameCount: 128 * 1024 * 1024, sampleRate: 1_000, channels: 1))
        // At 16 kHz the duration is within policy, but 32 decoded float channels exceed the allocation cap.
        XCTAssertThrowsError(try AudioNormalizer.preflight(frameCount: 9_600_000, sampleRate: 16_000, channels: 32))
    }

    func testCompatibleInputUsesFastPathWithoutChangingSamples() throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ))
        let input = try buffer(format: format, samples: [0.25, -0.5, 1.0, .nan])

        let output = try AudioNormalizer.normalize(input)

        XCTAssertEqual(output, [0.25, -0.5, 1.0, 0])
    }

    func testConverterDownmixesStereoAndResamples() throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: false
        ))
        let input = try stereoBuffer(format: format, left: [0.5, 0.5, 0.5], right: [-0.5, -0.5, -0.5])
        let normalizer = try AudioNormalizer(inputFormat: format)

        let output = try normalizer.append(input) + normalizer.finish()

        XCTAssertFalse(output.isEmpty)
        XCTAssertTrue(output.allSatisfy { abs($0) < 0.01 }, "opposite stereo channels should downmix near silence")
    }

    func testStreamingConverterRetainsStateAcrossChunks() throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let normalizer = try AudioNormalizer(inputFormat: format)
        let chunk = try buffer(format: format, samples: [Float](repeating: 0.2, count: 480))

        var output: [Float] = []
        for _ in 0..<10 { output += try normalizer.append(chunk) }
        output += try normalizer.finish()

        XCTAssertEqual(output.count, 1_600, accuracy: 2)
        XCTAssertTrue(output.dropFirst(4).dropLast(4).allSatisfy { abs($0 - 0.2) < 0.03 })
    }

    func testUneven44100HzChunksMatchOneShotAndFlushTail() throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 44_100,
            channels: 1,
            interleaved: false
        ))
        let samples = (0..<4_410).map { index in Float(sin(Double(index) * 0.031)) * 0.4 }
        let oneShot = try AudioNormalizer.normalize(buffer(format: format, samples: samples))
        let normalizer = try AudioNormalizer(inputFormat: format)
        let chunkSizes = [1, 17, 143, 2, 991, 33, 512, 7, 809, 5, 1_900]
        var streamed: [Float] = []
        var cursor = 0
        for size in chunkSizes {
            let end = min(cursor + size, samples.count)
            guard end > cursor else { continue }
            streamed += try normalizer.append(buffer(format: format, samples: Array(samples[cursor..<end])))
            cursor = end
        }
        if cursor < samples.count {
            streamed += try normalizer.append(buffer(format: format, samples: Array(samples[cursor...])))
        }
        streamed += try normalizer.finish()

        XCTAssertEqual(streamed.count, 1_600, accuracy: 1)
        XCTAssertEqual(streamed.count, oneShot.count)
        for (left, right) in zip(streamed, oneShot) {
            XCTAssertEqual(left, right, accuracy: 0.0001)
        }
    }

    func testLongStreamFlushesTheCompleteResampledTail() throws {
        let sampleRate = 48_000
        let seconds = 95
        let inputFrames = sampleRate * seconds
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: 1,
            interleaved: true
        ))
        let normalizer = try AudioNormalizer(inputFormat: format)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_192))
        let channel = try XCTUnwrap(buffer.mutableAudioBufferList.pointee.mBuffers.mData)
            .assumingMemoryBound(to: Float.self)
        var producedFrames = 0
        var consumedFrames = 0
        while consumedFrames < inputFrames {
            let count = min(8_192, inputFrames - consumedFrames)
            buffer.frameLength = AVAudioFrameCount(count)
            for index in 0..<count { channel[index] = 0.2 }
            producedFrames += try normalizer.append(buffer).count
            consumedFrames += count
        }
        producedFrames += try normalizer.finish().count

        XCTAssertEqual(producedFrames, seconds * 16_000,
                       "finish must drain the converter so the canonical stream reaches the source duration")
    }

    func testRejectsFormatChangeAndInputAfterFinish() throws {
        let inputFormat = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        let changedFormat = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false))
        let normalizer = try AudioNormalizer(inputFormat: inputFormat)
        _ = try normalizer.append(buffer(format: inputFormat, samples: [Float](repeating: 0.1, count: 480)))
        _ = try normalizer.finish()
        XCTAssertEqual(try normalizer.finish(), [])
        XCTAssertThrowsError(try normalizer.append(buffer(format: inputFormat, samples: [0.1])))

        let other = try AudioNormalizer(inputFormat: inputFormat)
        XCTAssertThrowsError(try other.append(buffer(format: changedFormat, samples: [0.1])))
    }

    func testIncompatibleInputRateIsRejected() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 500, channels: 1, interleaved: false))
        XCTAssertThrowsError(try AudioNormalizer(inputFormat: format))
        let valid = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        XCTAssertThrowsError(try AudioNormalizer(inputFormat: valid, outputSampleRate: .greatestFiniteMagnitude))
    }

    private func buffer(format: AVAudioFormat, samples: [Float]) throws -> AVAudioPCMBuffer {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        samples.withUnsafeBufferPointer { source in
            channel.update(from: source.baseAddress!, count: samples.count)
        }
        return buffer
    }

    private func stereoBuffer(format: AVAudioFormat, left: [Float], right: [Float]) throws -> AVAudioPCMBuffer {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(left.count)))
        buffer.frameLength = AVAudioFrameCount(left.count)
        let channels = try XCTUnwrap(buffer.floatChannelData)
        left.withUnsafeBufferPointer { channels[0].update(from: $0.baseAddress!, count: left.count) }
        right.withUnsafeBufferPointer { channels[1].update(from: $0.baseAddress!, count: right.count) }
        return buffer
    }
}
