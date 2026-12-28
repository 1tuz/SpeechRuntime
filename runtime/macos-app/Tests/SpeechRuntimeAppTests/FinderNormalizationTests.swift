import Foundation
import Darwin
import XCTest
@testable import SpeechRuntimeApp

final class FinderNormalizationTests: XCTestCase {
    func testRecoverySaveRefusesAnExistingFile() throws {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("finder-recovery-\(UUID()).txt")
        defer { try? FileManager.default.removeItem(at: destination) }
        try FinderTranscriptionQueue.writeRecoveredTranscript("first", to: destination)
        XCTAssertThrowsError(try FinderTranscriptionQueue.writeRecoveredTranscript("replacement", to: destination))
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "first")
    }

    func testNormalizationOptionsAreOptInAndSnapshottedForQueuedJob() throws {
        XCTAssertEqual(FinderNormalizationOptions(enabled: false), .disabled)
        let selected = FinderNormalizationOptions(enabled: true)
        var job = FinderJob(id: UUID(), source: URL(fileURLWithPath: "/tmp/input.wav"), model: "test-model")
        XCTAssertNil(job.normalizationOptions)
        XCTAssertTrue(job.snapshotNormalizationOptions(selected))
        job.state = .decoding
        XCTAssertFalse(job.snapshotNormalizationOptions(.disabled))
        XCTAssertEqual(job.normalizationOptions, selected)
    }

    func testOnlyProcessedOutputIsSavedAndFailuresAreNotReportedAsSuccess() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FinderNormalizationTests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let options = FinderNormalizationOptions(enabled: true)

        let failedSource = directory.appendingPathComponent("failed.wav")
        try Data([1]).write(to: failedSource)
        let rawText = "raw Kubernetes transcript\n"
        var normalizationFailed = false
        do {
            _ = try await FinderTranscriptionQueue.persistTranscript(rawText: rawText, for: failedSource, options: options) { _ in
                throw AppFailure("offline")
            }
        } catch {
            normalizationFailed = true
        }
        XCTAssertTrue(normalizationFailed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("failed Raw.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("failed.txt").path))
        let failedJob = FinderJob(id: UUID(), source: failedSource, model: "test", state: .failed)
        let failureSummary = FinderHUDMetrics.completionNotification(jobs: [failedJob])
        XCTAssertEqual(failureSummary.titleKey, "finder.notification.failed")
        XCTAssertEqual(failureSummary.completed, 0)

        let collisionSource = directory.appendingPathComponent("collision.wav")
        try Data([2]).write(to: collisionSource)
        let existingOutput = directory.appendingPathComponent("collision.txt")
        try Data("keep".utf8).write(to: existingOutput)
        let collisionResult = try await FinderTranscriptionQueue.persistTranscript(rawText: rawText, for: collisionSource, options: options) { _ in
            FinderNormalizationResponse(text: "normalized", warnings: [])
        }
        XCTAssertEqual(collisionResult.outputURL.lastPathComponent, "collision 1.txt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("collision Raw.txt").path))
        XCTAssertEqual(try String(contentsOf: existingOutput, encoding: .utf8), "keep")

        let successSource = directory.appendingPathComponent("success.wav")
        try Data([3]).write(to: successSource)
        let successful = try await FinderTranscriptionQueue.persistTranscript(rawText: rawText, for: successSource, options: options) { _ in
            return FinderNormalizationResponse(text: "normalized text\n", warnings: ["Dictionary warning."])
        }
        XCTAssertEqual(successful.outputURL.lastPathComponent, "success.txt")
        XCTAssertEqual(try String(contentsOf: successful.outputURL, encoding: .utf8), "normalized text\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("success Raw.txt").path))
        XCTAssertEqual(successful.warnings, ["Dictionary warning."])

        let plainSource = directory.appendingPathComponent("plain.wav")
        try Data([4]).write(to: plainSource)
        let unprocessed = try await FinderTranscriptionQueue.persistTranscript(rawText: rawText, for: plainSource, options: .disabled) { _ in
            throw AppFailure("normalizer must not run when opted out")
        }
        XCTAssertEqual(try String(contentsOf: unprocessed.outputURL, encoding: .utf8), rawText)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("plain Raw.txt").path))

        XCTAssertTrue(FinderOutputFailure.isPermissionDenied(EACCES))
        XCTAssertTrue(FinderOutputFailure.isPermissionDenied(EPERM))
        XCTAssertFalse(FinderOutputFailure.isPermissionDenied(EEXIST))
    }

    func testNormalizeRequestAuthenticatesAndRejectsMismatchedRawResponse() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FinderNormalizationAPITests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let tokenURL = directory.appendingPathComponent("token")
        try Data("test-token".utf8).write(to: tokenURL)
        let capture = URLRequestCapture()
        let endpoint = URL(string: "http://127.0.0.1:8477")!
        let mismatchedData = Data(#"{"raw_text":"different","text":"normalized","dictionary_revision":1,"dictionary_etag":"abc","edits":[],"suggestions":[],"warnings":[]}"#.utf8)
        let mismatchedAPI = RuntimeAPI(endpoint: endpoint, tokenURL: tokenURL) { request in
            capture.store(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (mismatchedData, response)
        }

        var rejected = false
        do { _ = try await mismatchedAPI.normalizeText("raw") }
        catch { rejected = true }
        XCTAssertTrue(rejected)
        let request = try XCTUnwrap(capture.load())
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/v1/text/normalize")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
        let body = try XCTUnwrap(request.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNil(object["profiles"])
        XCTAssertEqual(object["cleanup"] as? Bool, true)
        XCTAssertEqual(object["suggest_similar"] as? Bool, false)
        XCTAssertEqual(object["suggest_repairs"] as? Bool, false)

        let validData = Data(#"{"raw_text":"raw","text":"normalized","dictionary_revision":1,"dictionary_etag":"abc","edits":[],"suggestions":[],"warnings":[]}"#.utf8)
        let validAPI = RuntimeAPI(endpoint: endpoint, tokenURL: tokenURL) { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (validData, response)
        }
        let result = try await validAPI.normalizeText("raw")
        XCTAssertEqual(result.text, "normalized")
        XCTAssertTrue(result.warnings.isEmpty)
    }
}

private final class URLRequestCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var request: URLRequest?

    func store(_ request: URLRequest) {
        lock.lock(); defer { lock.unlock() }
        self.request = request
    }

    func load() -> URLRequest? {
        lock.lock(); defer { lock.unlock() }
        return request
    }
}
