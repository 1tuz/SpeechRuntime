import Foundation
import XCTest
@testable import SpeechRuntimeApp

final class FinderTranscriptionTests: XCTestCase {
    func testOverlapMergeRemovesRepeatedWordsAndKeepsPunctuation() {
        var transcript = FinderTranscriptAccumulator()
        transcript.append("Мы проверяем точность русского текста.")
        transcript.append("русского текста. Затем английские слова Kubernetes и PostgreSQL.")
        XCTAssertEqual(transcript.text, "Мы проверяем точность русского текста. Затем английские слова Kubernetes и PostgreSQL.")
        var english = FinderTranscriptAccumulator()
        english.append("hello world")
        english.append("WORLD, again")
        XCTAssertEqual(english.text, "hello world again")
    }

    func testWindowBufferIsBoundedAndCarriesOverlapIntoNextWindow() throws {
        var windows = FinderWindowBuffer(windowFrames: 10, overlapFrames: 2)
        windows.append((0..<11).map(Float.init))
        XCTAssertNil(windows.takeReady())
        windows.append([11, 12])
        XCTAssertEqual(try XCTUnwrap(windows.takeReady()), (0..<12).map(Float.init))
        XCTAssertEqual(windows.pending, [10, 11, 12])
        windows.append((13...22).map(Float.init))
        XCTAssertEqual(try XCTUnwrap(windows.takeReady()), (10..<22).map(Float.init))
        XCTAssertEqual(windows.finish(), [20, 21, 22])
    }

    func testAtomicTranscriptSavePreservesSourceAndNeverOverwritesCollision() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FinderTranscriptionTests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("meeting recording.wav")
        let original = Data([0, 1, 2, 3, 255])
        try original.write(to: source)
        let result = try FinderTranscriptionQueue.writeTranscript("Привет, Kubernetes.\n", for: source)
        XCTAssertEqual(result.lastPathComponent, "meeting recording Transcribed.txt")
        XCTAssertEqual(try Data(contentsOf: result), Data("Привет, Kubernetes.\n".utf8))
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: result.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try Data(contentsOf: source), original)

        XCTAssertThrowsError(try FinderTranscriptionQueue.writeTranscript("replacement\n", for: source))
        XCTAssertEqual(try Data(contentsOf: result), Data("Привет, Kubernetes.\n".utf8))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix(".speech-runtime-") }
        XCTAssertTrue(leftovers.isEmpty)
    }

    func testAtomicTranscriptSaveTreatsSymlinkAsCollision() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FinderSymlinkTests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("recording.wav")
        try Data([1, 2, 3]).write(to: source)
        let target = directory.appendingPathComponent("target.txt")
        let output = directory.appendingPathComponent("recording Transcribed.txt")
        try Data("keep".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: output, withDestinationURL: target)
        XCTAssertThrowsError(try FinderTranscriptionQueue.writeTranscript("replace", for: source))
        XCTAssertEqual(try Data(contentsOf: target), Data("keep".utf8))
        XCTAssertTrue(try FileManager.default.destinationOfSymbolicLink(atPath: output.path).contains("target.txt"))
    }

    func testMapTransportErrorReplacesConnectionFailuresWithServiceOffMessage() throws {
        for code in [NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost, NSURLErrorTimedOut, NSURLErrorCannotFindHost] {
            let mapped = FinderTranscriptionQueue.mapTransportError(NSError(domain: NSURLErrorDomain, code: code))
            let failure = try XCTUnwrap(mapped as? AppFailure, "HTTP error \(code) must map to AppFailure")
            XCTAssertEqual(failure.message, L("finder.error.serviceOff"))
        }
        let unrelated = NSError(domain: "SpeechRuntimeTests", code: 42)
        let passed = FinderTranscriptionQueue.mapTransportError(unrelated)
        XCTAssertTrue((passed as NSError) === unrelated, "unrelated errors must pass through unchanged")
    }

    @MainActor
    func testStartFailsQueuedJobsWhenServiceIsNotReady() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FinderQueueStartTests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("clip.wav")
        try Data([0, 1, 2, 3]).write(to: source)
        let queue = FinderTranscriptionQueue(
            ensureRuntimeReady: { throw AppFailure("service is off") },
            validateModel: { _ in })
        try queue.enqueue([source], model: "test-model")
        queue.start()
        for _ in 0..<40 {
            if queue.jobs.allSatisfy({ $0.state == .failed }) { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(queue.jobs.map(\.state), [.failed])
        XCTAssertEqual(queue.jobs.first?.detail, "service is off")
        XCTAssertEqual(queue.readinessError, "service is off")
    }
}
