import Foundation
import XCTest
@testable import SpeechTextTools

final class TextToolsTests: XCTestCase {
    func testExactAliasesPreserveMixedCaseAndReplaceTechnicalTerms() throws {
        let document = DictionaryDocument(entries: [
            .init(id: "helm", canonical: "Helm", aliases: ["хельм"]),
            .init(id: "kubernetes", canonical: "Kubernetes", aliases: ["кубернетис"]),
        ])

        let result = try TranscriptNormalizer.normalize(
            "Установи ХЕльм и кубернетис для кластера.",
            document: document,
            profiles: ["default"]
        )

        XCTAssertEqual(result.text, "Установи Helm и Kubernetes для кластера.")
        XCTAssertEqual(result.rawText, "Установи ХЕльм и кубернетис для кластера.")
        XCTAssertEqual(result.dictionaryRevision, document.revision)

        let withoutCleanup = try TranscriptNormalizer.normalize(
            "хельм  kubernetes",
            document: document,
            profiles: ["default"],
            cleanup: false
        )
        XCTAssertEqual(withoutCleanup.text, "Helm  Kubernetes")

        let unicodeDocument = DictionaryDocument(entries: [
            .init(id: "elan", canonical: "Élan", aliases: ["e\u{301}lan"]),
            .init(id: "c", canonical: "C language", aliases: ["си"]),
        ])
        let unicodeInput = "🙂 e\u{301}lan C++ C# .NET си"
        let unicodeResult = try TranscriptNormalizer.normalize(unicodeInput, document: unicodeDocument, profiles: ["default"])
        XCTAssertEqual(unicodeResult.text, "🙂 Élan C++ C# .NET C language")
        XCTAssertEqual(unicodeResult.edits.first?.start, 3) // UTF-16 offset after the emoji and space.
        XCTAssertEqual(unicodeResult.edits.first?.length, 5) // Decomposed alias occupies five UTF-16 code units.
    }

    func testExactMatchingRespectsWordAndSentenceBoundariesAndNegation() throws {
        let document = DictionaryDocument(entries: [
            .init(id: "helm", canonical: "Helm", aliases: ["хельм"]),
            .init(id: "kube_cluster", canonical: "Kubernetes cluster", aliases: ["Helm cluster"]),
        ])
        let input = "Не ставь хельм. В слове хельмовая нет замены; хельм\nхельм"

        let result = try TranscriptNormalizer.normalize(input, document: document, profiles: ["default"])

        XCTAssertEqual(result.text, "Не ставь Helm. В слове хельмовая нет замены; Helm\nHelm")

        let phraseResult = try TranscriptNormalizer.normalize(
            "хельм\ncluster; хельм cluster; Helm cluster",
            document: document,
            profiles: ["default"]
        )
        XCTAssertEqual(phraseResult.text, "Helm\ncluster; Helm cluster; Kubernetes cluster")
        XCTAssertEqual(phraseResult.edits.count, 3)

        let punctuationResult = try TranscriptNormalizer.normalize(
            "C C++ C# .NET .NET. CI/CD",
            document: DictionaryDocument(entries: [
                .init(id: "c", canonical: "C language", aliases: ["C"]),
                .init(id: "cplusplus", canonical: "C Plus Plus", aliases: ["C++"]),
                .init(id: "csharp", canonical: "C Sharp", aliases: ["C#"]),
                .init(id: "dotnet", canonical: "DotNet", aliases: [".NET"]),
            ]),
            profiles: ["default"]
        )
        XCTAssertEqual(punctuationResult.text, "C language C Plus Plus C Sharp DotNet DotNet. CI/CD")

        let repairDocument = DictionaryDocument()
        let repair = try TranscriptNormalizer.normalize(
            "дай мне три, ой четыре",
            document: repairDocument,
            profiles: ["default"],
            cleanup: false,
            suggestRepairs: true
        )
        XCTAssertEqual(repair.text, "дай мне три, ой четыре")
        XCTAssertEqual(repair.suggestions.map(\.observed), ["три, ой четыре"])

        let negatedRepair = try TranscriptNormalizer.normalize(
            "не три, ой четыре",
            document: repairDocument,
            profiles: ["default"],
            suggestRepairs: true
        )
        XCTAssertTrue(negatedRepair.suggestions.isEmpty)

        let versionNumbers = try TranscriptNormalizer.normalize(
            "версия 1.3 ой 1.4",
            document: repairDocument,
            profiles: ["default"],
            suggestRepairs: true
        )
        XCTAssertTrue(versionNumbers.suggestions.isEmpty)
    }

    func testAmbiguousAliasDocumentIsRejected() {
        let document = DictionaryDocument(entries: [
            .init(id: "one", canonical: "One", aliases: ["общий"]),
            .init(id: "two", canonical: "Two", aliases: ["ОБЩИЙ"]),
        ])
        XCTAssertThrowsError(try document.validate())
        XCTAssertThrowsError(try DictionaryDocument(entries: [.init(id: "spaced", canonical: " Helm ", aliases: [])]).validate())
    }

    func testFuzzySuggestionsDoNotRewriteAndIgnoreShortTerms() throws {
        let document = DictionaryDocument(entries: [
            .init(id: "kubernetes", canonical: "Kubernetes", aliases: ["кубернетис"], suggestSimilar: true),
            .init(id: "helm", canonical: "Helm", aliases: ["хельм"], suggestSimilar: true),
            .init(id: "database", canonical: "PostgreSQL database", aliases: ["постгрес база"], suggestSimilar: true),
        ])

        let result = try TranscriptNormalizer.normalize(
            "кубернетис kubernetez хельмн PostgreSQLdatabase",
            document: document,
            profiles: ["default"],
            suggestSimilar: true
        )

        XCTAssertEqual(result.text, "Kubernetes kubernetez хельмн PostgreSQLdatabase")
        XCTAssertTrue(result.suggestions.contains { $0.observed == "kubernetez" })
        XCTAssertFalse(result.suggestions.contains { $0.observed == "хельмн" })
        XCTAssertFalse(result.suggestions.contains { $0.observed == "PostgreSQLdatabase" })
    }

    func testMalformedExternalFileReturnsLastGoodSnapshotAndWarning() async throws {
        let (directory, url) = try temporaryURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictionaryStore(url: url)
        let saved = try await store.save(DictionaryDocument(revision: 4, entries: [
            .init(id: "helm", canonical: "Helm", aliases: ["хельм"]),
        ]), expected: nil)
        try Data("{broken".utf8).write(to: url)

        let loaded = try await store.load()

        XCTAssertEqual(loaded.document, saved.document)
        XCTAssertNotNil(loaded.warning)
        XCTAssertEqual(loaded.sourceData, saved.sourceData)
    }

    func testSaveRejectsExternalByteChangeEvenWithSameRevision() async throws {
        let (directory, url) = try temporaryURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictionaryStore(url: url)
        let initial = try await store.save(DictionaryDocument(revision: 2), expected: nil)
        var externallyEdited = initial.document
        externallyEdited.entries = [.init(id: "local", canonical: "Local", aliases: [])]
        let bytes = try JSONEncoder().encode(externallyEdited)
        try bytes.write(to: url)

        do {
            _ = try await store.save(DictionaryDocument(revision: 3), expected: initial.sourceData)
            XCTFail("Expected optimistic concurrency conflict")
        } catch DictionaryError.changed {
            // Exact source bytes, not revision alone, guard against lost updates.
        }
    }

    func testSaveRefusesSymlinkWithoutOverwritingTarget() async throws {
        let (directory, url) = try temporaryURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("target.json")
        let original = Data("leave this file alone".utf8)
        try original.write(to: target)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        let store = DictionaryStore(url: url)

        do {
            _ = try await store.save(DictionaryDocument.starter, expected: nil)
            XCTFail("Expected symlink rejection")
        } catch DictionaryError.unsafeFile {
            XCTAssertEqual(try Data(contentsOf: target), original)
        }
    }

    private func temporaryURL() throws -> (URL, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpeechTextToolsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (directory, directory.appendingPathComponent("dictionary.json"))
    }
}
