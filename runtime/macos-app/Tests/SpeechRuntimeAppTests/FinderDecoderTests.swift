import AVFoundation
import Darwin
import Foundation
import XCTest
@testable import SpeechRuntimeApp

final class FinderDecoderTests: XCTestCase {
    func testFFmpegContainerDurationParsing() {
        XCTAssertEqual(FinderMediaDecoder.parseDuration("  Duration: 01:00:09.56, start: 0.000000, bitrate: 976 kb/s"), 3609.56)
        XCTAssertNil(FinderMediaDecoder.parseDuration("  Duration: N/A, start: 0.000000"))
    }

    func testAccessDeniedRecognitionSupportsActionableTCCFlow() {
        XCTAssertTrue(FinderMediaDecoder.isAccessDenied(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))))
        XCTAssertTrue(FinderMediaDecoder.isAccessDenied(NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadNoPermission.rawValue)))
        XCTAssertFalse(FinderMediaDecoder.isAccessDenied(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))))
        XCTAssertEqual(FinderFileAccessFailure(filename: "sample.m4a").errorDescription,
                       String(format: L("finder.error.access"), "sample.m4a"))
    }

    func testBundledDecoderFormatMatrixWhenFixturesAreProvided() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let helperPath = env["SPEECH_RUNTIME_FFMPEG_PATH"],
              let fixturePath = env["SPEECH_RUNTIME_FIXTURE_DIRECTORY"] else {
            throw XCTSkip("Run scripts/test-finder-decoder.sh to build the pinned decoder and fixtures.")
        }
        let helper = URL(fileURLWithPath: helperPath)
        let directory = URL(fileURLWithPath: fixturePath, isDirectory: true)
        let names = ["wav", "mp3", "aac", "m4a", "alac", "flac", "ogg", "opus", "caf",
                     "mp4", "mov", "mkv", "avi", "webm"]
        for name in names {
            let source = directory.appendingPathComponent("fixture.\(name)")
            var frames = 0
            try await FinderMediaDecoder.decodeWithFFmpeg(source, helper: helper) { buffer in
                XCTAssertEqual(buffer.format.commonFormat, .pcmFormatFloat32)
                XCTAssertGreaterThan(buffer.format.sampleRate, 0)
                frames += Int(buffer.frameLength)
            }
            XCTAssertGreaterThan(frames, 0, "No audio frames decoded from \(name)")
        }
    }

    func testNativeReadersThenFallbackDecodeTheFixtureMatrix() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let helperPath = env["SPEECH_RUNTIME_FFMPEG_PATH"],
              let fixturePath = env["SPEECH_RUNTIME_FIXTURE_DIRECTORY"] else {
            throw XCTSkip("Run scripts/test-finder-decoder.sh to build the pinned decoder and fixtures.")
        }
        let helper = URL(fileURLWithPath: helperPath)
        let directory = URL(fileURLWithPath: fixturePath, isDirectory: true)
        let names = ["wav", "mp3", "aac", "m4a", "alac", "flac", "ogg", "opus", "caf",
                     "mp4", "mov", "mkv", "avi", "webm"]
        for name in names {
            let source = directory.appendingPathComponent("fixture.\(name)")
            var frames = 0
            try await FinderMediaDecoder.decode(source, ffmpegURL: helper) { buffer in
                frames += Int(buffer.frameLength)
            }
            XCTAssertGreaterThan(frames, 0, "No audio frames decoded from \(name)")
        }
    }

    func testConsumerErrorIsNotRetriedThroughAnotherDecoder() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let fixturePath = env["SPEECH_RUNTIME_FIXTURE_DIRECTORY"] else {
            throw XCTSkip("Run scripts/test-finder-decoder.sh to generate decoder fixtures.")
        }
        let source = URL(fileURLWithPath: fixturePath, isDirectory: true).appendingPathComponent("fixture.wav")
        var calls = 0
        do {
            try await FinderMediaDecoder.decode(source, ffmpegURL: URL(fileURLWithPath: "/does-not-exist")) { _ in
                calls += 1
                throw AppFailure("consumer failure")
            }
            XCTFail("Expected consumer failure")
        } catch {
            XCTAssertEqual(error.localizedDescription, "consumer failure")
        }
        XCTAssertEqual(calls, 1)
    }

    func testDecoderCancellationKillsUnresponsiveChildWithinBound() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FinderDecoderCancel-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("input.wav")
        try Data().write(to: input)
        let helper = directory.appendingPathComponent("ignore-term")
        let ready = directory.appendingPathComponent("ready")
        let python = "import signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); open(\"\(ready.path)\",\"w\").close(); time.sleep(30)"
        let script = "#!/bin/sh\nexec /usr/bin/python3 -c '\(python)'\n"
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)

        let task = Task {
            try await FinderMediaDecoder.decodeWithFFmpeg(input, helper: helper) { _ in }
        }
        // A cold hosted runner can need several seconds to spawn python3. Only the
        // cancellation bound below is what this test measures.
        for _ in 0..<2_000 where !FileManager.default.fileExists(atPath: ready.path) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        guard FileManager.default.fileExists(atPath: ready.path) else {
            task.cancel()
            return XCTFail("Unresponsive decoder helper did not start within 20 seconds")
        }
        let start = Date()
        task.cancel()
        do {
            try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 1.5)
            XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }
}
