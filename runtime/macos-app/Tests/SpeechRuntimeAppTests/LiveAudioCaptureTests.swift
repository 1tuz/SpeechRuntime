#if os(macOS)
import AVFoundation
import SpeechRuntimeCore
import XCTest
@testable import SpeechRuntimeApp

final class LiveAudioCaptureTests: XCTestCase {
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    private func buffer(_ values: [Float]) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(values.count))!
        buffer.frameLength = AVAudioFrameCount(values.count)
        for (index, value) in values.enumerated() { buffer.floatChannelData![0][index] = value }
        return buffer
    }

    /// Runs `body` against a fresh sink and returns everything it forwarded.
    private func forwarded(_ mode: AudioSource, _ body: (LiveAudioCapture) -> Void) async -> [[Float]] {
        let capture = LiveAudioCapture(mode: mode)
        body(capture)
        capture.finish()
        var chunks: [[Float]] = []
        for await chunk in capture.samples { chunks.append(chunk) }
        return chunks
    }

    func testEachSourceIsForwardedOnlyWhenSelected() async throws {
        let microphone = await forwarded(.microphone) { capture in
            try! capture.attachMicrophone(format: self.format)
            capture.appendSystem([0.9])
            capture.append(self.buffer([0.2, 0.4]))
        }
        XCTAssertEqual(microphone, [[0.2, 0.4]])

        let system = await forwarded(.system) { capture in
            capture.appendSystem([0.1, 0.3])
        }
        XCTAssertEqual(system, [[0.1, 0.3]])

        let ignored = await forwarded(.microphone) { capture in
            capture.appendSystem([0.1])
        }
        XCTAssertEqual(ignored, [])
    }

    func testMixedSourceAveragesSystemAudioIntoMicrophoneChunks() async throws {
        let mixed = await forwarded(.microphoneAndSystem) { capture in
            try! capture.attachMicrophone(format: self.format)
            capture.appendSystem([1, 1, 1])
            capture.append(self.buffer([0.5, 0.5]))
            capture.append(self.buffer([0.5]))
            capture.append(self.buffer([0.5]))
        }
        XCTAssertEqual(mixed, [[0.75, 0.75], [0.75], [0.25]])
    }

    func testSystemAudioNeverLagsBehindByMoreThanASecond() async throws {
        let limit = Int(AudioNormalizer.outputSampleRate)
        let mixed = await forwarded(.microphoneAndSystem) { capture in
            try! capture.attachMicrophone(format: self.format)
            capture.appendSystem([Float](repeating: 1, count: limit + 5_000))
            capture.append(self.buffer([Float](repeating: 0, count: limit + 1)))
        }
        // The oldest second of system audio was dropped; the tail is mixed with silence.
        XCTAssertEqual(mixed.count, 1)
        XCTAssertEqual(mixed[0].count, limit + 1)
        XCTAssertEqual(mixed[0].first, 0.5)
        XCTAssertEqual(mixed[0].last, 0)

        let switched = await forwarded(.microphone) { capture in
            capture.appendSystem([1, 1])
            capture.setMode(.system)
            capture.appendSystem([0.25])
        }
        XCTAssertEqual(switched, [[0.25]])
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
