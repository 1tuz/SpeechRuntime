#if os(macOS)
import AVFoundation
import SpeechRuntimeCore
import XCTest
@testable import SpeechRuntimeApp

final class LiveAudioCaptureTests: XCTestCase {
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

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
}
#endif
