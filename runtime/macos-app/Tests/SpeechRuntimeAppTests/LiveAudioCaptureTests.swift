#if os(macOS)
import AVFoundation
import SpeechRuntimeCore
import XCTest
@testable import SpeechRuntimeApp

final class LiveAudioCaptureTests: XCTestCase {
    func testVoiceProcessingUsesFirstChannelWithoutChangingDefaultDownmix() async throws {
        let stereo = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false))
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: 480))
        input.frameLength = 480
        for i in 0..<480 {
            input.floatChannelData![0][i] = 0.5
            input.floatChannelData![1][i] = -0.5
        }
        let capture = LiveAudioCapture(mode: .microphone)
        try capture.attachMicrophone(format: stereo, voiceProcessing: true)
        capture.append(input)
        capture.finish()
        var peak: Float = 0
        for await packet in capture.samples {
            peak = max(peak, packet.samples.map { abs($0) }.max() ?? 0)
        }
        XCTAssertGreaterThan(peak, 0.3)
    }
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    func testDiagnosticsSeparateTracksAndResetOnModeChange() throws {
        let capture = LiveAudioCapture(mode: .microphoneAndSystem)
        try capture.attachMicrophone(format: format)
        capture.appendSystem([0.7])
        XCTAssertEqual(capture.signalSnapshot(for: .microphone).packets, 0)
        XCTAssertEqual(capture.signalSnapshot(for: .system).packets, 1)
        capture.append(buffer([0.2]))
        XCTAssertEqual(capture.signalSnapshot(for: .microphone).peak, 0.2, accuracy: 0.0001)
        capture.setMode(.microphone)
        XCTAssertEqual(capture.signalSnapshot(for: .microphone).packets, 0)
        XCTAssertEqual(capture.signalSnapshot(for: .system).packets, 0)
        capture.finish()
    }

    func testMicrophoneFormatCanChangeDuringSession() throws {
        let capture = LiveAudioCapture(mode: .microphone)
        try capture.attachMicrophone(format: format)
        capture.append(buffer([0.3, 0.4]))
        let changed = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        try capture.attachMicrophone(format: changed)
        let next = AVAudioPCMBuffer(pcmFormat: changed, frameCapacity: 480)!
        next.frameLength = 480
        capture.append(next)
        XCTAssertNil(capture.failure)
        capture.finish()
    }

    func testSignalSnapshotDistinguishesMissingSilentAndVoicedAudio() throws {
        let capture = LiveAudioCapture(mode: .microphone)
        XCTAssertEqual(capture.signalSnapshot().packets, 0)
        try capture.attachMicrophone(format: format)
        capture.append(buffer([0, 0, 0]))
        XCTAssertEqual(capture.signalSnapshot().packets, 1)
        XCTAssertEqual(capture.signalSnapshot().peak, 0)
        capture.append(buffer([0.3, -0.5]))
        XCTAssertEqual(capture.signalSnapshot().packets, 2)
        XCTAssertEqual(capture.signalSnapshot().level, 0.5, accuracy: 0.0001)
        capture.append(buffer([0, 0]))
        XCTAssertEqual(capture.signalSnapshot().level, 0)
        XCTAssertEqual(capture.signalSnapshot().peak, 0.5, accuracy: 0.0001)
        capture.finish()
    }

    private func buffer(_ values: [Float]) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(values.count))!
        buffer.frameLength = AVAudioFrameCount(values.count)
        for (index, value) in values.enumerated() { buffer.floatChannelData![0][index] = value }
        return buffer
    }

    /// Runs `body` against a fresh capture and returns its source-tagged packets.
    private func forwarded(_ mode: AudioSource, _ body: (LiveAudioCapture) -> Void) async -> [LiveAudioPacket] {
        let capture = LiveAudioCapture(mode: mode)
        body(capture)
        capture.finish()
        var chunks: [LiveAudioPacket] = []
        for await chunk in capture.samples { chunks.append(chunk) }
        return chunks
    }

    func testEachSourceIsForwardedOnlyWhenSelected() async throws {
        let microphone = await forwarded(.microphone) { capture in
            try! capture.attachMicrophone(format: self.format)
            capture.appendSystem([0.9])
            capture.append(self.buffer([0.2, 0.4]))
        }
        XCTAssertEqual(microphone.map(\.track), [.microphone])
        XCTAssertEqual(microphone.map(\.samples), [[0.2, 0.4]])

        let system = await forwarded(.system) { capture in
            capture.appendSystem([0.1, 0.3])
        }
        XCTAssertEqual(system.map(\.track), [.system])
        XCTAssertEqual(system.map(\.samples), [[0.1, 0.3]])

        let ignored = await forwarded(.microphone) { capture in
            capture.appendSystem([0.1])
        }
        XCTAssertTrue(ignored.isEmpty)
    }

    func testMixedSourceKeepsMicrophoneAndSystemAudioSeparate() async throws {
        let packets = await forwarded(.microphoneAndSystem) { capture in
            try! capture.attachMicrophone(format: self.format)
            capture.appendSystem([1, 1, 1])
            capture.append(self.buffer([0.5, 0.5]))
            capture.append(self.buffer([0.5]))
            capture.append(self.buffer([0.5]))
        }
        XCTAssertEqual(packets.map(\.track), [.system, .microphone, .microphone, .microphone])
        XCTAssertEqual(packets.map(\.samples), [[1, 1, 1], [0.5, 0.5], [0.5], [0.5]])
    }

    func testSystemAudioLengthIsIndependentOfMicrophoneChunks() async throws {
        let packets = await forwarded(.microphoneAndSystem) { capture in
            try! capture.attachMicrophone(format: self.format)
            capture.appendSystem([Float](repeating: 1, count: 5_000))
            capture.append(self.buffer([Float](repeating: 0, count: 2_000)))
        }
        XCTAssertEqual(packets.map(\.track), [.system, .microphone])
        XCTAssertEqual(packets[0].samples.count, 5_000)
        XCTAssertEqual(packets[1].samples.count, 2_000)
        XCTAssertTrue(packets[1].samples.allSatisfy { $0 == 0 })

        let switched = await forwarded(.microphone) { capture in
            capture.appendSystem([1, 1])
            capture.setMode(.system)
            capture.appendSystem([0.25])
        }
        XCTAssertEqual(switched.map(\.track), [.system])
        XCTAssertEqual(switched.map(\.samples), [[0.25]])
    }

    func testSourceModesKnowTheirInputs() {
        XCTAssertTrue(AudioSource.microphone.usesMicrophone)
        XCTAssertFalse(AudioSource.microphone.usesSystem)
        XCTAssertTrue(AudioSource.microphoneAndSystem.usesMicrophone)
        XCTAssertTrue(AudioSource.microphoneAndSystem.usesSystem)
        XCTAssertFalse(AudioSource.system.usesMicrophone)
        XCTAssertTrue(AudioSource.system.usesSystem)
    }

    func testSystemAudioBufferListCapacityIncludesEveryChannel() throws {
        let oneChannel = try SystemAudioCapture.audioBufferListByteCount(channelCount: 1)
        let sixChannels = try SystemAudioCapture.audioBufferListByteCount(channelCount: 6)
        XCTAssertEqual(
            sixChannels,
            oneChannel + MemoryLayout<AudioBuffer>.size * 5
        )
        XCTAssertThrowsError(try SystemAudioCapture.audioBufferListByteCount(channelCount: 0))
    }

    func testSystemAudioPCMBufferPreservesAllChannels() throws {
        let channelCount: AVAudioChannelCount = 2
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: channelCount,
            interleaved: false
        )!
        let frames = 32
        let source = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        source.frameLength = AVAudioFrameCount(frames)
        let channels = source.floatChannelData!
        for channel in 0..<Int(channelCount) {
            for frame in 0..<frames {
                channels[channel][frame] = Float(channel + 1)
            }
        }

        let result = try SystemAudioCapture.pcmBuffer(
            from: source.mutableAudioBufferList,
            format: format,
            frameCount: frames
        )

        XCTAssertEqual(result.format.channelCount, channelCount)
        XCTAssertEqual(result.frameLength, AVAudioFrameCount(frames))
        for channel in 0..<Int(channelCount) {
            for frame in 0..<frames {
                XCTAssertEqual(result.floatChannelData![channel][frame], Float(channel + 1))
            }
        }
    }
}
#endif
