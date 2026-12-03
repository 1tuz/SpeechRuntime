#if os(macOS)
import AVFoundation
import Foundation

/// A capture input the dictation picker can name explicitly. `id` is the stable
/// `AVCaptureDevice.uniqueID`, so a saved selection survives re-enumeration and
/// device name changes across reboots.
struct MicrophoneDeviceDescriptor: Identifiable, Hashable {
    let id: String
    let name: String
    let isSystemDefault: Bool
}

/// Discovery of recordable microphones. `nil` selection always means "follow the
/// system default input", exactly like the pre-device-picker behavior.
enum MicrophoneDevices {
    static func available() -> (devices: [MicrophoneDeviceDescriptor], defaultID: String?) {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        let defaultID = AVCaptureDevice.default(for: .audio)?.uniqueID
        let devices = discovery.devices
            .filter { $0.isConnected }
            .map { device in
                MicrophoneDeviceDescriptor(
                    id: device.uniqueID,
                    name: device.localizedName,
                    isSystemDefault: device.uniqueID == defaultID
                )
            }
            .sorted { lhs, rhs in
                if lhs.isSystemDefault != rhs.isSystemDefault { return lhs.isSystemDefault }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        return (devices, defaultID)
    }
}

/// Captures one explicitly chosen microphone through `AVCaptureSession`.
///
/// `AVAudioEngine`'s input node always follows the system default input, so an
/// explicit device needs its own capture object. The session is configured and
/// run on a private queue because `startRunning()` blocks and must stay off the
/// main actor; every sample buffer is converted to non-interleaved Float32 with
/// one `AVAudioConverter` per observed input format and forwarded on that queue,
/// mirroring the engine tap's threading.
// AVCaptureSession and its converter state are confined to sessionQueue.
final class MicrophoneDeviceCapture: NSObject, @unchecked Sendable {
    /// Reports the concrete input format before any sample is delivered, so the
    /// shared normalizer can be (re)built while nothing else holds it.
    private let attach: (AVAudioFormat) -> Void
    private let handler: (AVAudioPCMBuffer, TimeInterval?) -> Void
    private let failure: (Error) -> Void

    private let sessionQueue = DispatchQueue(label: "sr.mic-device-capture")
    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    let deviceID: String
    private var stopped = false
    private var input: AVCaptureDeviceInput?

    // State below is touched on `sessionQueue` only (delegate callbacks and
    // `start()`/`stop()` all run there).
    private var converters: [ObjectIdentifier: AVAudioConverter] = [:]
    private var timelineAnchor: TimeInterval?
    private var timelineFrames = 0

    init(deviceID: String,
         attach: @escaping (AVAudioFormat) -> Void,
         handler: @escaping (AVAudioPCMBuffer, TimeInterval?) -> Void,
         failure: @escaping (Error) -> Void) {
        self.deviceID = deviceID
        self.attach = attach
        self.handler = handler
        self.failure = failure
        super.init()
    }

    /// Resolves the device, publishes its format, configures the session and
    /// starts it. Every failure is reported by throwing exactly once.
    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            sessionQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: LiveCaptureError.message(L("live.microphone.missing")))
                    return
                }
                do {
                    guard let device = AVCaptureDevice(uniqueID: self.deviceID), device.isConnected else {
                        throw LiveCaptureError.message(L("live.mic.device.gone"))
                    }
                    let input = try AVCaptureDeviceInput(device: device)
                    let format = AVAudioFormat(cmAudioFormatDescription: device.activeFormat.formatDescription)
                    guard format.sampleRate > 0, format.channelCount > 0 else {
                        throw LiveCaptureError.message(L("live.microphone.missing"))
                    }
                    // The normalizer must exist before the first buffer arrives.
                    self.attach(format)
                    self.session.beginConfiguration()
                    self.session.addInput(input)
                    self.output.setSampleBufferDelegate(self, queue: self.sessionQueue)
                    self.session.addOutput(self.output)
                    self.session.commitConfiguration()
                    self.session.startRunning()
                    self.input = input
                    self.stopped = false
                    self.converters.removeAll()
                    self.timelineAnchor = nil
                    self.timelineFrames = 0
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.stopped = true
            self.output.setSampleBufferDelegate(nil, queue: nil)
            if let input = self.input, self.session.inputs.contains(input) {
                self.session.removeInput(input)
            }
            if self.session.outputs.contains(self.output) {
                self.session.removeOutput(self.output)
            }
            self.session.stopRunning()
            self.input = nil
        }
    }
}

extension MicrophoneDeviceCapture: AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard !stopped else { return }
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
        let sourceFormat = AVAudioFormat(cmAudioFormatDescription: description)
        guard sourceFormat.sampleRate > 0, sourceFormat.channelCount > 0 else { return }
        let frames = Int(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frames > 0 else { return }
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: sourceFormat.sampleRate,
                                         channels: max(1, sourceFormat.channelCount),
                                         interleaved: false) else { return }

        // AudioBufferList stores its first buffer inline; the others follow it
        // contiguously, sized for the stream's channel count.
        let channels = max(1, Int(sourceFormat.channelCount))
        let listByteCount = MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.size * (channels - 1)
        let rawList = UnsafeMutableRawPointer.allocate(byteCount: listByteCount,
                                                       alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawList.deallocate() }
        let list = rawList.assumingMemoryBound(to: AudioBufferList.self)
        list.pointee.mNumberBuffers = UInt32(channels)
        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: list,
            bufferListSize: listByteCount,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return }
        // The list points into `blockBuffer`; keep it alive for the conversion.
        withExtendedLifetime(blockBuffer) {
            guard let converted = Self.convert(UnsafePointer(list), frames: frames,
                                                source: sourceFormat, target: target, cache: &converters) else {
                failure(LiveCaptureError.message(L("live.mic.device.format")))
                return
            }
            handler(converted, timeline(of: sampleBuffer, sampleRate: sourceFormat.sampleRate, frames: frames))
        }
    }

    /// Capture timeline in host-time seconds, the same domain the engine tap
    /// and the system-audio track use. The first buffer's timestamp anchors it;
    /// afterwards time advances by delivered frames, so device jitter cannot
    /// break the converter's continuity checks.
    private func timeline(of sampleBuffer: CMSampleBuffer, sampleRate: Double, frames: Int) -> TimeInterval? {
        defer { timelineFrames += frames }
        if let timelineAnchor {
            return timelineAnchor + Double(timelineFrames) / sampleRate
        }
        let pts = sampleBuffer.presentationTimeStamp
        guard pts.isValid, pts.value >= 0 else { return nil }
        let seconds = pts.timescale == 1_000_000_000
            ? AVAudioTime.seconds(forHostTime: UInt64(pts.value))
            : CMTimeGetSeconds(pts)
        guard seconds.isFinite else { return nil }
        timelineAnchor = seconds
        return seconds
    }

    private static func convert(_ list: UnsafePointer<AudioBufferList>, frames: Int,
                                source: AVAudioFormat, target: AVAudioFormat,
                                cache: inout [ObjectIdentifier: AVAudioConverter]) -> AVAudioPCMBuffer? {
        let key = ObjectIdentifier(source)
        let converter: AVAudioConverter
        if let cached = cache[key] {
            converter = cached
        } else {
            guard let created = AVAudioConverter(from: source, to: target) else { return nil }
            cache[key] = created
            converter = created
        }
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(frames)) else {
            return nil
        }
        guard let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(frames)) else {
            return nil
        }
        input.frameLength = AVAudioFrameCount(frames)
        let sourceBuffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        let inputBuffers = UnsafeMutableAudioBufferListPointer(input.mutableAudioBufferList)
        guard sourceBuffers.count == inputBuffers.count else { return nil }
        for index in sourceBuffers.indices {
            let sourceBuffer = sourceBuffers[index]
            let inputBuffer = inputBuffers[index]
            guard let sourceData = sourceBuffer.mData, let inputData = inputBuffer.mData,
                  sourceBuffer.mDataByteSize <= inputBuffer.mDataByteSize else { return nil }
            memcpy(inputData, sourceData, Int(sourceBuffer.mDataByteSize))
        }
        output.frameLength = 0
        var fed = false
        let status = converter.convert(to: output, error: nil) { _, inputStatus in
            guard !fed else {
                inputStatus.pointee = .endOfStream
                return nil
            }
            fed = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, output.frameLength > 0 else { return nil }
        return output
    }
}
#endif
