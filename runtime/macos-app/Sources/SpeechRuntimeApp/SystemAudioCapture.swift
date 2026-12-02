#if os(macOS)
import AVFoundation
import Foundation
import ScreenCaptureKit
import SpeechRuntimeCore

/// System audio through ScreenCaptureKit. macOS asks for permission on the
/// first start. Buffers arrive in the system's format and are converted here to
/// the runtime's canonical mono 16 kHz samples.
final class SystemAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "SpeechRuntime.system-audio")
    private var stream: SCStream?
    private var normalizer: AudioNormalizer?
    private let handler: ([Float]) -> Void
    private let failure: (Error) -> Void

    init(handler: @escaping ([Float]) -> Void, failure: @escaping (Error) -> Void) {
        self.handler = handler
        self.failure = failure
    }

    func start() async throws {
      do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw LiveCaptureError.message(L("live.systemAudio.noDisplay"))
        }
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        // Dictated text must not be fed back as audio when the Mac speaks it.
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = 48_000
        configuration.channelCount = 2
        let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []),
                              configuration: configuration, delegate: self)
        // No `.screen` output is registered, so only audio is delivered.
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        try await stream.startCapture()
        store(stream)
      } catch {
        let failure = error as NSError
        if failure.domain == SCStreamErrorDomain && failure.code == SCStreamError.Code.userDeclined.rawValue {
            throw LiveCaptureError.message(L("live.systemAudio.denied"))
        }
        throw error
      }
    }

    func stop() {
        guard let stream = takeStream() else { return }
        Task { _ = try? await stream.stopCapture() }
    }

    private func store(_ stream: SCStream) {
        lock.lock(); self.stream = stream; lock.unlock()
    }

    private func takeStream() -> SCStream? {
        lock.lock(); defer { lock.unlock() }
        let stream = self.stream
        self.stream = nil
        return stream
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid,
              let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
        let format = AVAudioFormat(cmAudioFormatDescription: formatDescription)
        var bufferList = AudioBufferList()
        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: nil, bufferListOut: &bufferList,
            bufferListSize: MemoryLayout<AudioBufferList>.size, blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0, blockBufferOut: &blockBuffer
        )
        guard status == noErr, blockBuffer != nil,
              let pcm = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: &bufferList, deallocator: nil) else { return }
        pcm.frameLength = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        do {
            let samples = try normalizer(for: format).append(pcm)
            if !samples.isEmpty { handler(samples) }
        } catch { failure(error) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) { failure(error) }

    /// Callbacks arrive on one serial queue; the normalizer keeps the resampler
    /// state, so it is created once per stream format.
    private func normalizer(for format: AVAudioFormat) throws -> AudioNormalizer {
        lock.lock(); defer { lock.unlock() }
        if let normalizer, normalizer.inputFormat == format { return normalizer }
        let created = try AudioNormalizer(inputFormat: format)
        normalizer = created
        return created
    }
}
#endif
