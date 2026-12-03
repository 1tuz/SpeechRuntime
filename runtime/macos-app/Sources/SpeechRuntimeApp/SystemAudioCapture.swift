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
    private var timelineStart: TimeInterval?
    private var inputEndTime: TimeInterval?
    private var outputSampleCount = 0
    private var hasSeenInput = false
    private var timelineValid = true
    private let handler: ([Float], TimeInterval?) -> Void
    private let failure: (Error) -> Void

    init(handler: @escaping ([Float], TimeInterval?) -> Void, failure: @escaping (Error) -> Void) {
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
        guard type == .audio else { return }
        guard sampleBuffer.isValid,
              let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) else {
            failure(LiveCaptureError.message("System audio sample has no valid format description"))
            return
        }
        let format = AVAudioFormat(cmAudioFormatDescription: formatDescription)
        guard format.sampleRate.isFinite, format.sampleRate > 0,
              format.channelCount > 0 else {
            failure(LiveCaptureError.message("System audio sample has an invalid audio format"))
            return
        }
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0, frameCount <= Int(AVAudioFrameCount.max) else { return }

        let channels = Int(format.channelCount)
        let listByteCount: Int
        do {
            listByteCount = try Self.audioBufferListByteCount(channelCount: channels)
        } catch {
            failure(error)
            return
        }
        let rawList = UnsafeMutableRawPointer.allocate(
            byteCount: listByteCount,
            alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawList.deallocate() }
        let bufferList = rawList.assumingMemoryBound(to: AudioBufferList.self)
        bufferList.pointee.mNumberBuffers = UInt32(channels)
        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: nil, bufferListOut: bufferList,
            bufferListSize: listByteCount, blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0, blockBufferOut: &blockBuffer
        )
        guard status == noErr else {
            failure(LiveCaptureError.message("Could not read system audio buffers (status \(status))"))
            return
        }
        guard blockBuffer != nil else {
            failure(LiveCaptureError.message("System audio buffer storage is unavailable"))
            return
        }
        defer { withExtendedLifetime(blockBuffer) {} }
        do {
            let pcm = try Self.pcmBuffer(from: bufferList, format: format, frameCount: frameCount)
            let inputTime = hostCaptureTime(for: sampleBuffer, stream: stream)
            let outputSampleOffset = outputSampleCount
            let samples = try normalizer(for: format).append(pcm)
            let captureTime = outputCaptureTime(
                inputTime: inputTime,
                inputFrameCount: Int(pcm.frameLength),
                inputSampleRate: format.sampleRate,
                outputSampleOffset: outputSampleOffset)
            outputSampleCount += samples.count
            if !samples.isEmpty {
                handler(samples, captureTime)
            }
        } catch { failure(error) }
    }

    static func audioBufferListByteCount(channelCount: Int) throws -> Int {
        guard channelCount > 0,
              channelCount <= 32 else {
            throw LiveCaptureError.message("System audio format has an invalid channel count")
        }
        let extraBufferCount = channelCount - 1
        let (extraBytes, overflow) = MemoryLayout<AudioBuffer>.size.multipliedReportingOverflow(by: extraBufferCount)
        let (byteCount, additionOverflow) = MemoryLayout<AudioBufferList>.size.addingReportingOverflow(extraBytes)
        guard !overflow, !additionOverflow else {
            throw LiveCaptureError.message("System audio buffer list is too large")
        }
        return byteCount
    }

    static func pcmBuffer(
        from bufferList: UnsafeMutablePointer<AudioBufferList>,
        format: AVAudioFormat,
        frameCount: Int
    ) throws -> AVAudioPCMBuffer {
        guard frameCount > 0, frameCount <= Int(AVAudioFrameCount.max),
              let pcm = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: bufferList, deallocator: nil) else {
            throw LiveCaptureError.message("Could not create a PCM buffer for system audio")
        }
        pcm.frameLength = AVAudioFrameCount(frameCount)
        return pcm
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) { failure(error) }

    /// Callbacks arrive on one serial queue; the normalizer keeps the resampler
    /// state, so it is created once per stream format.
    private func normalizer(for format: AVAudioFormat) throws -> AudioNormalizer {
        lock.lock(); defer { lock.unlock() }
        if let normalizer {
            guard normalizer.inputFormat.isEqual(format) else {
                throw LiveCaptureError.message("System audio format changed during capture")
            }
            return normalizer
        }
        let created = try AudioNormalizer(inputFormat: format)
        normalizer = created
        return created
    }

    private func hostCaptureTime(for sampleBuffer: CMSampleBuffer, stream: SCStream) -> TimeInterval? {
        guard let sourceClock = stream.synchronizationClock else { return nil }
        let presentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard presentationTime.isValid, presentationTime.isNumeric else { return nil }
        let hostTime = CMSyncConvertTime(
            presentationTime,
            from: sourceClock,
            to: CMClockGetHostTimeClock())
        let seconds = CMTimeGetSeconds(hostTime)
        return seconds.isFinite ? seconds : nil
    }

    private func outputCaptureTime(
        inputTime: TimeInterval?, inputFrameCount: Int, inputSampleRate: Double, outputSampleOffset: Int
    ) -> TimeInterval? {
        guard let inputTime, inputTime.isFinite,
              inputFrameCount >= 0, inputSampleRate.isFinite, inputSampleRate > 0 else {
            timelineValid = false
            hasSeenInput = true
            return nil
        }
        if let inputEndTime {
            let tolerance = 2 / inputSampleRate
            guard abs(inputTime - inputEndTime) <= tolerance else {
                timelineValid = false
                return nil
            }
        } else if hasSeenInput || outputSampleCount > 0 {
            timelineValid = false
        } else {
            timelineStart = inputTime
        }
        hasSeenInput = true
        inputEndTime = inputTime + Double(inputFrameCount) / inputSampleRate
        guard timelineValid, let timelineStart else { return nil }
        return timelineStart + Double(outputSampleOffset) / AudioNormalizer.outputSampleRate
    }
}
#endif
