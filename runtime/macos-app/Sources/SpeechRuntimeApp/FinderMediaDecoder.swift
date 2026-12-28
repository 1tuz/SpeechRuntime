#if os(macOS)
import AVFoundation
import CoreMedia
import Darwin
import Foundation

/// Decodes one source into bounded native float PCM buffers. AVFoundation stays
/// first in the chain; the bundled LGPL FFmpeg helper only handles native gaps.
enum FinderMediaDecoder {
    struct MissingAudioTrack: LocalizedError {
        var errorDescription: String? { L("finder59.missingTrack") }
    }
    /// FFmpeg can read container duration even when AVAudioFile cannot open the
    /// media (notably MKV). Probe metadata only; no audio is decoded here.
    static func estimatedDurationSeconds(_ url: URL, ffmpegURL: URL? = nil) -> Double? {
        let helper = ffmpegURL ?? Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/sr-media-decode")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { return nil }
        let process = Process()
        process.executableURL = helper
        process.arguments = ["-nostdin", "-hide_banner", "-i", url.path]
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        guard (try? process.run()) != nil else { return nil }
        let output = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return parseDuration(String(decoding: output, as: UTF8.self))
    }

    static func parseDuration(_ output: String) -> Double? {
        guard let line = output.split(separator: "\n").first(where: { $0.contains("Duration:") }),
              let value = line.components(separatedBy: "Duration:").dropFirst().first?
                .split(separator: ",").first?.trimmingCharacters(in: .whitespaces),
              value != "N/A" else { return nil }
        let parts = value.split(separator: ":")
        guard parts.count == 3,
              let hours = Double(parts[0]), let minutes = Double(parts[1]), let seconds = Double(parts[2]),
              minutes < 60, seconds < 60 else { return nil }
        let total = hours * 3600 + minutes * 60 + seconds
        return total.isFinite && total > 0 ? total : nil
    }

    static func decode(
        _ url: URL,
        ffmpegURL: URL? = nil,
        audioTrackIndex: Int = 0,
        consume: (AVAudioPCMBuffer) async throws -> Void
    ) async throws {
        var emittedAnyBuffer = false
        let emit: (AVAudioPCMBuffer) async throws -> Void = { buffer in
            emittedAnyBuffer = true
            try await consume(buffer)
        }
        do {
            try await decodeWithAssetReader(url, audioTrackIndex: audioTrackIndex, consume: emit)
            return
        } catch is CancellationError { throw CancellationError() }
        catch let error as MissingAudioTrack { throw error }
        catch {
            if emittedAnyBuffer { throw error }
            if isAccessDenied(error) {
                throw FinderFileAccessFailure(filename: url.lastPathComponent)
            }
        }

        do {
            if audioTrackIndex != 0 { throw MissingAudioTrack() }
            try await decodeWithAudioFile(url, consume: emit)
            return
        } catch is CancellationError { throw CancellationError() }
        catch {
            if emittedAnyBuffer { throw error }
            if isAccessDenied(error) {
                throw FinderFileAccessFailure(filename: url.lastPathComponent)
            }
        }

        let helper = ffmpegURL ?? Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/sr-media-decode")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw AppFailure(L("finder.error.decode"))
        }
        do { try await decodeWithFFmpeg(url, helper: helper, audioTrackIndex: audioTrackIndex, consume: emit) }
        catch is CancellationError { throw CancellationError() }
        catch {
            if emittedAnyBuffer { throw error }
            if isAccessDenied(error) { throw FinderFileAccessFailure(filename: url.lastPathComponent) }
            throw AppFailure(L("finder.error.decode"))
        }
    }

    /// `AVAssetReader` is not `Sendable`, but the reading loop stays confined to
    /// the decoding task; the cancellation handler only calls `cancelReading()`,
    /// which AVFoundation supports from another thread to interrupt a blocked
    /// `copyNextSampleBuffer()`.
    private final class CancellableReader: @unchecked Sendable {
        let reader: AVAssetReader
        init(_ reader: AVAssetReader) { self.reader = reader }
        func cancel() { reader.cancelReading() }
    }

    static func isAccessDenied(_ error: Error) -> Bool {
        let cocoa = error as NSError
        if cocoa.domain == NSCocoaErrorDomain && cocoa.code == CocoaError.fileReadNoPermission.rawValue { return true }
        if cocoa.domain == NSPOSIXErrorDomain && cocoa.code == Int(EACCES) { return true }
        if let underlying = cocoa.userInfo[NSUnderlyingErrorKey] as? Error, isAccessDenied(underlying) { return true }
        return false
    }

    private static func decodeWithAudioFile(
        _ url: URL,
        consume: (AVAudioPCMBuffer) async throws -> Void
    ) async throws {
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0, file.length <= Int64.max / 4 else { throw AppFailure(L("finder.error.empty")) }
        let format = file.processingFormat
        let capacity: AVAudioFrameCount = 16_384
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            throw AppFailure(L("finder.error.decode"))
        }
        while file.framePosition < file.length {
            try Task.checkCancellation()
            let remaining = file.length - file.framePosition
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(Int64(capacity), remaining)))
            guard buffer.frameLength > 0 else { break }
            try await consume(buffer)
        }
    }

    private static func decodeWithAssetReader(
        _ url: URL,
        audioTrackIndex: Int,
        consume: (AVAudioPCMBuffer) async throws -> Void
    ) async throws {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw AppFailure(L("finder.error.empty")) }
        guard tracks.indices.contains(audioTrackIndex) else { throw MissingAudioTrack() }
        let track = tracks[audioTrackIndex]
        let descriptions = try await track.load(.formatDescriptions)
        guard let description = descriptions.first,
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              stream.mSampleRate >= 1_000, stream.mSampleRate <= 384_000,
              stream.mChannelsPerFrame > 0, stream.mChannelsPerFrame <= 32 else {
            throw AppFailure(L("finder.error.decode"))
        }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                   sampleRate: stream.mSampleRate,
                                   channels: stream.mChannelsPerFrame,
                                   interleaved: true)
        guard let format else { throw AppFailure(L("finder.error.decode")) }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: stream.mSampleRate,
            AVNumberOfChannelsKey: Int(stream.mChannelsPerFrame),
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw AppFailure(L("finder.error.decode")) }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? AppFailure(L("finder.error.decode")) }
        defer { if reader.status == .reading { reader.cancelReading() } }
        let cancellable = CancellableReader(reader)
        try await withTaskCancellationHandler {
            while let sample = output.copyNextSampleBuffer() {
                try Task.checkCancellation()
                guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
                guard let block = CMSampleBufferGetDataBuffer(sample) else {
                    throw AppFailure(L("finder.error.decode"))
                }
                let bytes = CMBlockBufferGetDataLength(block)
                let frameBytes = Int(stream.mChannelsPerFrame) * MemoryLayout<Float>.size
                guard bytes > 0, bytes % frameBytes == 0 else { throw AppFailure(L("finder.error.decode")) }
                var offset = 0
                let chunkLimit = frameBytes * 8_192
                while offset < bytes {
                    try Task.checkCancellation()
                    let byteCount = min(chunkLimit, bytes - offset)
                    let alignedCount = byteCount - byteCount % frameBytes
                    let frames = alignedCount / frameBytes
                    guard frames > 0,
                          let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else {
                        throw AppFailure(L("finder.error.decode"))
                    }
                    let status = pcm.mutableAudioBufferList.pointee.mBuffers.mData.map { destination in
                        CMBlockBufferCopyDataBytes(block, atOffset: offset, dataLength: alignedCount, destination: destination)
                    } ?? kCMBlockBufferBadPointerParameterErr
                    guard status == kCMBlockBufferNoErr else { throw AppFailure(L("finder.error.decode")) }
                    pcm.mutableAudioBufferList.pointee.mBuffers.mDataByteSize = UInt32(alignedCount)
                    pcm.frameLength = AVAudioFrameCount(frames)
                    try await consume(pcm)
                    offset += alignedCount
                }
            }
            guard reader.status == .completed else { throw reader.error ?? AppFailure(L("finder.error.decode")) }
        } onCancel: {
            cancellable.cancel()
        }
    }

    static func decodeWithFFmpeg(
        _ url: URL,
        helper: URL,
        audioTrackIndex: Int = 0,
        consume: (AVAudioPCMBuffer) async throws -> Void
    ) async throws {
        try Task.checkCancellation()
        let process = Process()
        let termination = DispatchSemaphore(value: 0)
        let output = Pipe()
        process.terminationHandler = { _ in termination.signal() }
        process.executableURL = helper
        process.arguments = ["-nostdin", "-v", "error", "-threads", "1", "-max_alloc", "16777216",
                            "-i", url.path, "-map", "0:a:\(audioTrackIndex)", "-vn", "-sn", "-dn", "-c:a", "pcm_f32le", "-f", "wav", "pipe:1"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        do {
            try await withTaskCancellationHandler {
                let audio = try readWAVHeader(output.fileHandleForReading)
                let channels = audio.channels
                let rate = audio.sampleRate
                guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                                 channels: channels, interleaved: true) else {
                    throw AppFailure(L("finder.error.decode"))
                }
                guard channels > 0, channels <= 32, rate >= 1_000, rate <= 384_000,
                      audio.blockAlign == channels * 4 else {
                    throw AppFailure(L("finder.error.decode"))
                }
                let frameBytes = Int(channels) * MemoryLayout<Float>.size
                var remainder = Data()
                while let chunk = try output.fileHandleForReading.read(upToCount: 64 * 1024), !chunk.isEmpty {
                    try Task.checkCancellation()
                    remainder.append(chunk)
                    let alignedCount = remainder.count - remainder.count % frameBytes
                    var offset = 0
                    while offset < alignedCount {
                        let byteCount = min(alignedCount - offset, frameBytes * 8_192)
                        let frames = byteCount / frameBytes
                        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
                              let destination = pcm.mutableAudioBufferList.pointee.mBuffers.mData else {
                            throw AppFailure(L("finder.error.decode"))
                        }
                        remainder.withUnsafeBytes { raw in
                            destination.copyMemory(from: raw.baseAddress!.advanced(by: offset), byteCount: byteCount)
                        }
                        pcm.mutableAudioBufferList.pointee.mBuffers.mDataByteSize = UInt32(byteCount)
                        pcm.frameLength = AVAudioFrameCount(frames)
                        try await consume(pcm)
                        offset += byteCount
                    }
                    if alignedCount > 0 { remainder.removeFirst(alignedCount) }
                }
                guard remainder.isEmpty else { throw AppFailure(L("finder.error.decode")) }
                try reap(process, termination)
                guard process.terminationStatus == 0 else { throw AppFailure(L("finder.error.decode")) }
            } onCancel: {
                if process.isRunning {
                    process.terminate()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                        if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
                    }
                }
            }
        } catch {
            do { try terminateAndReap(process, termination) } catch { }
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    private static func readWAVHeader(_ handle: FileHandle) throws -> (channels: UInt32, sampleRate: Double, blockAlign: UInt32) {
        let riff = try readExactly(handle, count: 12)
        guard riff.prefix(4) == Data("RIFF".utf8), riff[8..<12] == Data("WAVE".utf8) else {
            throw AppFailure(L("finder.error.decode"))
        }
        var format: (channels: UInt32, sampleRate: Double, blockAlign: UInt32, isFloat32: Bool)?
        while true {
            let chunk = try readExactly(handle, count: 8)
            let name = chunk.prefix(4)
            let size = UInt64(chunk.uint32LE(at: 4))
            if name == Data("fmt ".utf8) {
                guard size >= 16, size <= 4_096 else { throw AppFailure(L("finder.error.decode")) }
                let bytes = try readExactly(handle, count: Int(size))
                let tag = bytes.uint16LE(at: 0)
                let channels = UInt32(bytes.uint16LE(at: 2))
                let rate = Double(bytes.uint32LE(at: 4))
                let blockAlign = UInt32(bytes.uint16LE(at: 12))
                let bits = bytes.uint16LE(at: 14)
                let isFloat = tag == 3 || (tag == 0xfffe && size >= 40 && bytes.uint32LE(at: 24) == 3)
                if size % 2 == 1 { _ = try readExactly(handle, count: 1) }
                format = (channels, rate, blockAlign, isFloat && bits == 32)
            } else if name == Data("data".utf8) {
                guard let format, format.isFloat32 else { throw AppFailure(L("finder.error.decode")) }
                return (format.channels, format.sampleRate, format.blockAlign)
            } else {
                var remaining = size + (size % 2)
                while remaining > 0 {
                    let skipped = min(remaining, 64 * 1024)
                    _ = try readExactly(handle, count: Int(skipped))
                    remaining -= skipped
                }
            }
        }
    }

    private static func terminateAndReap(_ process: Process, _ termination: DispatchSemaphore) throws {
        if process.isRunning {
            process.terminate()
            if termination.wait(timeout: .now() + 2) == .timedOut {
                _ = kill(process.processIdentifier, SIGKILL)
                guard termination.wait(timeout: .now() + 2) == .success else {
                    throw AppFailure("Finder decoder did not stop after cancellation.")
                }
            }
        } else {
            _ = termination.wait(timeout: .now() + 2)
        }
    }

    private static func reap(_ process: Process, _ termination: DispatchSemaphore) throws {
        if termination.wait(timeout: .now() + 3) == .timedOut {
            if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
            guard termination.wait(timeout: .now() + 2) == .success else {
                throw AppFailure("Finder decoder did not exit after reaching end of audio.")
            }
        }
    }

    private static func readExactly(_ handle: FileHandle, count: Int) throws -> Data {
        var result = Data(capacity: count)
        while result.count < count {
            guard let next = try handle.read(upToCount: count - result.count), !next.isEmpty else {
                throw AppFailure(L("finder.error.decode"))
            }
            result.append(next)
        }
        return result
    }
}

private extension Data {
    func uint16LE(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }
    func uint32LE(at offset: Int) -> UInt32 {
        UInt32(self[offset]) | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16) | (UInt32(self[offset + 3]) << 24)
    }
}
#endif
