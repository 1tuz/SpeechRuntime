import CryptoKit
import XCTest

@testable import SREnhanceCore

final class LocalVqeBundleTests: XCTestCase {

    private var fixtureRoot: URL!
    private var bundle: URL!

    override func setUpWithError() throws {
        fixtureRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("sr-enhance-tests-\(UUID().uuidString)", isDirectory: true)
        bundle = fixtureRoot.appendingPathComponent(LocalVqeBundle.directoryName, isDirectory: true)
        try FileManager.default.createDirectory(
            at: bundle.appendingPathComponent("analytics", isDirectory: true),
            withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: bundle.appendingPathComponent("weights", isDirectory: true),
            withIntermediateDirectories: true)
        // Correct pinned sizes, arbitrary (wrong) content.
        for file in LocalVqeBundle.files {
            try Data(repeating: 0xA5, count: Int(file.bytes))
                .write(to: bundle.appendingPathComponent(file.path))
        }
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: fixtureRoot)
    }

    // MARK: - Verifier against the pinned manifest

    func testVerifyFailsWithDigestForWrongContent() throws {
        XCTAssertThrowsError(try LocalVqeBundle.verify(bundle: bundle)) { error in
            XCTAssertEqual(
                error as? LocalVqeBundle.VerificationError,
                .digest("analytics/coremldata.bin"))
        }
    }

    func testVerifyFailsForMissingFile() throws {
        try FileManager.default.removeItem(at: bundle.appendingPathComponent("model.mil"))
        XCTAssertThrowsError(try LocalVqeBundle.verify(bundle: bundle)) { error in
            XCTAssertEqual(
                error as? LocalVqeBundle.VerificationError,
                .missing("model.mil"))
        }
    }

    func testVerifyFailsForWrongSize() throws {
        let path = bundle.appendingPathComponent("weights/weight.bin")
        try FileManager.default.removeItem(at: path)
        try Data(repeating: 0xA5, count: Int(LocalVqeBundle.files[3].bytes) + 7).write(to: path)
        XCTAssertThrowsError(try LocalVqeBundle.verify(bundle: bundle)) { error in
            XCTAssertEqual(
                error as? LocalVqeBundle.VerificationError,
                .size("weights/weight.bin"))
        }
    }

    func testVerifyFailsForUnexpectedEntry() throws {
        try Data("extra".utf8).write(to: bundle.appendingPathComponent("weights/extra.bin"))
        XCTAssertThrowsError(try LocalVqeBundle.verify(bundle: bundle)) { error in
            XCTAssertEqual(
                error as? LocalVqeBundle.VerificationError,
                .unexpected("weights/extra.bin"))
        }
    }

    func testVerifyFailsForSymlinkEntry() throws {
        try FileManager.default.createSymbolicLink(
            at: bundle.appendingPathComponent("link.bin"),
            withDestinationURL: fixtureRoot.appendingPathComponent("elsewhere"))
        XCTAssertThrowsError(try LocalVqeBundle.verify(bundle: bundle)) { error in
            XCTAssertEqual(
                error as? LocalVqeBundle.VerificationError,
                .unexpected("link.bin"))
        }
    }

    func testVerifyFailsWhenBundlePathIsARegularFile() throws {
        let file = fixtureRoot.appendingPathComponent("not-a-bundle")
        try Data("junk".utf8).write(to: file)
        XCTAssertThrowsError(try LocalVqeBundle.verify(bundle: file)) { error in
            XCTAssertEqual(
                error as? LocalVqeBundle.VerificationError,
                .notDirectory)
        }
    }

    // MARK: - Pinned manifest shape

    func testManifestShape() {
        XCTAssertEqual(LocalVqeBundle.files.count, 4)
        XCTAssertEqual(LocalVqeBundle.totalBytes, 19_597_477)
        XCTAssertEqual(LocalVqeBundle.repository, "FluidInference/localvqe-coreml")
        XCTAssertEqual(LocalVqeBundle.revision, "4205430781c240397073d6f7bf676fb4c732fc12")
        XCTAssertEqual(LocalVqeBundle.directoryName, "localvqe-v1.3-4.8M-16ms.mlmodelc")
        XCTAssertEqual(LocalVqeBundle.engine, "localvqe-v1.3-4.8M-16ms")
        XCTAssertEqual(LocalVqeBundle.license, "Apache-2.0")
        XCTAssertEqual(LocalVqeBundle.revision.count, 40)
        XCTAssertTrue(LocalVqeBundle.revision.allSatisfy(\.isHexDigit))
        for file in LocalVqeBundle.files {
            XCTAssertEqual(file.sha256.count, 64, file.path)
            XCTAssertTrue(file.sha256.allSatisfy(\.isHexDigit), file.path)
        }
    }

    // MARK: - Verifier against a tiny test manifest

    func testVerifyPassesForMatchingTinyManifest() throws {
        let tiny = fixtureRoot.appendingPathComponent("tiny.mlmodelc", isDirectory: true)
        try FileManager.default.createDirectory(
            at: tiny.appendingPathComponent("sub", isDirectory: true),
            withIntermediateDirectories: true)
        let topContent = Data((0..<1000).map { UInt8(truncatingIfNeeded: $0) })
        let nestedContent = Data("nested-payload".utf8)
        try topContent.write(to: tiny.appendingPathComponent("a.bin"))
        try nestedContent.write(to: tiny.appendingPathComponent("sub/b.bin"))

        let manifest = [
            LocalVqeBundle.File(
                path: "a.bin",
                bytes: Int64(topContent.count),
                sha256: Self.hex(SHA256.hash(data: topContent))),
            LocalVqeBundle.File(
                path: "sub/b.bin",
                bytes: Int64(nestedContent.count),
                sha256: Self.hex(SHA256.hash(data: nestedContent))),
        ]
        try LocalVqeBundle.verify(bundle: tiny, files: manifest)
    }

    func testVerifyAgainstTinyManifestRejectsWrongDigest() throws {
        let tiny = fixtureRoot.appendingPathComponent("tiny2.mlmodelc", isDirectory: true)
        try FileManager.default.createDirectory(at: tiny, withIntermediateDirectories: true)
        let content = Data("payload".utf8)
        try content.write(to: tiny.appendingPathComponent("a.bin"))
        let manifest = [
            LocalVqeBundle.File(path: "a.bin", bytes: Int64(content.count), sha256: String(repeating: "0", count: 64))
        ]
        XCTAssertThrowsError(try LocalVqeBundle.verify(bundle: tiny, files: manifest)) { error in
            XCTAssertEqual(error as? LocalVqeBundle.VerificationError, .digest("a.bin"))
        }
    }

    // MARK: - MODEL_LOCK.json agreement

    /// The spike's checked-in lock file must pin exactly the same bundle as
    /// `LocalVqeBundle.files`. Reached relative to this test file:
    /// SREnhanceCoreTests -> Tests -> enhance -> runtime -> repository root.
    func testModelLockMatchesPinnedBundle() throws {
        let lockURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("../../../../experiments/localvqe/MODEL_LOCK.json")
            .standardizedFileURL
        _ = try XCTUnwrap(
            FileManager.default.fileExists(atPath: lockURL.path),
            "MODEL_LOCK.json is not reachable at \(lockURL.path)")
        let data = try Data(contentsOf: lockURL)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let revision = try XCTUnwrap(json["revision"] as? String)
        XCTAssertEqual(revision, LocalVqeBundle.revision)

        let entries = try XCTUnwrap(json["files"] as? [[String: Any]])
        XCTAssertEqual(entries.count, LocalVqeBundle.files.count)
        var lockFiles: [String: (bytes: Int64, sha256: String)] = [:]
        for entry in entries {
            let path = try XCTUnwrap(entry["path"] as? String)
            let bytes = try XCTUnwrap(entry["bytes"] as? Int)
            let sha256 = try XCTUnwrap(entry["sha256"] as? String)
            lockFiles[path] = (Int64(bytes), sha256)
        }
        let expectedPaths = Set(
            LocalVqeBundle.files.map { LocalVqeBundle.directoryName + "/" + $0.path })
        XCTAssertEqual(Set(lockFiles.keys), expectedPaths)
        for file in LocalVqeBundle.files {
            let entry = try XCTUnwrap(lockFiles[LocalVqeBundle.directoryName + "/" + file.path])
            XCTAssertEqual(entry.bytes, file.bytes, file.path)
            XCTAssertEqual(entry.sha256, file.sha256, file.path)
        }
    }

    private static func hex(_ digest: SHA256Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
