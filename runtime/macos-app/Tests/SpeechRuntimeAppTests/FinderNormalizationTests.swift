import Foundation
import Darwin
import XCTest
@testable import SpeechRuntimeApp

final class FinderNormalizationTests: XCTestCase {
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

    func testRawOutputSurvivesNormalizationFailureAndNormalizedOutputCollision() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FinderNormalizationTests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let options = FinderNormalizationOptions(enabled: true)

        let failedSource = directory.appendingPathComponent("failed.wav")
        try Data([1]).write(to: failedSource)
        let rawText = "raw Kubernetes transcript\n"
        var apiFailure: FinderRawPreservedFailure?
        do {
            _ = try await FinderTranscriptionQueue.persistTranscript(rawText: rawText, for: failedSource, options: options) { _ in
                throw AppFailure("offline")
            }
        } catch let failure as FinderRawPreservedFailure {
            apiFailure = failure
        } catch {
            XCTFail("Expected a raw-preserved normalization failure, got \(error)")
        }
        let savedRaw = try XCTUnwrap(apiFailure?.rawURL)
        XCTAssertEqual(try String(contentsOf: savedRaw, encoding: .utf8), rawText)
        XCTAssertTrue(apiFailure?.localizedDescription.contains(savedRaw.lastPathComponent) == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("failed Transcribed.txt").path))

        let collisionSource = directory.appendingPathComponent("collision.wav")
        try Data([2]).write(to: collisionSource)
        let existingOutput = directory.appendingPathComponent("collision Transcribed.txt")
        try Data("keep".utf8).write(to: existingOutput)
        var collisionFailure: FinderRawPreservedFailure?
        do {
            _ = try await FinderTranscriptionQueue.persistTranscript(rawText: rawText, for: collisionSource, options: options) { _ in
                FinderNormalizationResponse(text: "normalized", warnings: [])
            }
        } catch let failure as FinderRawPreservedFailure {
            collisionFailure = failure
        } catch {
            XCTFail("Expected collision to retain the raw transcript, got \(error)")
        }
        let collisionRaw = try XCTUnwrap(collisionFailure?.rawURL)
        XCTAssertEqual(try String(contentsOf: collisionRaw, encoding: .utf8), rawText)
        XCTAssertEqual(try String(contentsOf: existingOutput, encoding: .utf8), "keep")

        let successSource = directory.appendingPathComponent("success.wav")
        try Data([3]).write(to: successSource)
        let successful = try await FinderTranscriptionQueue.persistTranscript(rawText: rawText, for: successSource, options: options) { _ in
            return FinderNormalizationResponse(text: "normalized text\n", warnings: ["Dictionary warning."])
        }
        XCTAssertEqual(successful.rawURL?.lastPathComponent, "success Raw.txt")
        XCTAssertEqual(successful.outputURL.lastPathComponent, "success Transcribed.txt")
        XCTAssertEqual(try String(contentsOf: try XCTUnwrap(successful.rawURL), encoding: .utf8), rawText)
        XCTAssertEqual(try String(contentsOf: successful.outputURL, encoding: .utf8), "normalized text\n")
        XCTAssertEqual(successful.warnings, ["Dictionary warning."])

        let plainSource = directory.appendingPathComponent("plain.wav")
        try Data([4]).write(to: plainSource)
        let unprocessed = try await FinderTranscriptionQueue.persistTranscript(rawText: rawText, for: plainSource, options: .disabled) { _ in
            throw AppFailure("normalizer must not run when opted out")
        }
        XCTAssertNil(unprocessed.rawURL)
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
