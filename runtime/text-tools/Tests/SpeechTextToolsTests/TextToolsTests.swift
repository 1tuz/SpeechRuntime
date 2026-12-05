import Foundation
import XCTest
@testable import SpeechTextTools

final class TextToolsTests: XCTestCase {
    func testDictionaryAllowsMoreThanOneThousandTermsWithinBound() throws {
        let entries = (0..<1_100).map { index in
            DictionaryEntry(id: "term-\(index)", canonical: "Tool\(index)", aliases: [])
        }
        XCTAssertNoThrow(try DictionaryDocument(entries: entries).validate())
        let overflow = (1...DictionaryDocument.maximumEntries).map { index in
            DictionaryEntry(id: "extra-\(index)", canonical: "Extra\(index)", aliases: [])
        }
        XCTAssertThrowsError(try DictionaryDocument(entries: [entries[0]] + overflow).validate())
    }

    func testIndexRebuildsAfterSameRevisionContentChange() throws {
        let before = DictionaryDocument(revision: 7, entries: [
            .init(id: "fastapi", canonical: "FastAPI", aliases: ["фаст апи"]),
        ])
        let after = DictionaryDocument(revision: 7, entries: [
            .init(id: "fastapi", canonical: "FastAPI", aliases: ["быстрый апи"]),
        ])
        XCTAssertEqual(try TranscriptNormalizer.normalize("фаст апи", document: before).text, "FastAPI")
        XCTAssertEqual(try TranscriptNormalizer.normalize("фаст апи", document: after).text, "фаст апи")
        XCTAssertEqual(try TranscriptNormalizer.normalize("быстрый апи", document: after).text, "FastAPI")
    }

    func testExactAliasesPreserveMixedCaseAndReplaceTechnicalTerms() throws {
        let document = DictionaryDocument(entries: [
            .init(id: "helm", canonical: "Helm", aliases: ["хельм"]),
            .init(id: "kubernetes", canonical: "Kubernetes", aliases: ["кубернетис"]),
        ])

        let result = try TranscriptNormalizer.normalize(
            "Установи ХЕльм и кубернетис для кластера.",
            document: document
        )

        XCTAssertEqual(result.text, "Установи Helm и Kubernetes для кластера.")
        XCTAssertEqual(result.rawText, "Установи ХЕльм и кубернетис для кластера.")
        XCTAssertEqual(result.dictionaryRevision, document.revision)

        let withoutCleanup = try TranscriptNormalizer.normalize(
            "хельм  kubernetes",
            document: document,
            cleanup: false
        )
        XCTAssertEqual(withoutCleanup.text, "Helm  Kubernetes")

        let unicodeDocument = DictionaryDocument(entries: [
            .init(id: "elan", canonical: "Élan", aliases: ["e\u{301}lan"]),
            .init(id: "c", canonical: "C language", aliases: ["си"]),
        ])
        let unicodeInput = "🙂 e\u{301}lan C++ C# .NET си"
        let unicodeResult = try TranscriptNormalizer.normalize(unicodeInput, document: unicodeDocument)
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

        let result = try TranscriptNormalizer.normalize(input, document: document)

        XCTAssertEqual(result.text, "Не ставь Helm. В слове хельмовая нет замены; Helm\nHelm")

        let phraseResult = try TranscriptNormalizer.normalize(
            "хельм\ncluster; хельм cluster; Helm cluster",
            document: document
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
            ])
        )
        XCTAssertEqual(punctuationResult.text, "C language C Plus Plus C Sharp DotNet DotNet. CI/CD")

        let repairDocument = DictionaryDocument()
        let repair = try TranscriptNormalizer.normalize(
            "дай мне три, ой четыре",
            document: repairDocument,
            cleanup: false,
            suggestRepairs: true
        )
        XCTAssertEqual(repair.text, "дай мне три, ой четыре")
        XCTAssertEqual(repair.suggestions.map(\.observed), ["три, ой четыре"])

        let repairCases: [(input: String, observed: String, replacement: String)] = [
            ("дай 3, ой 4", "3, ой 4", "4"),
            ("3, ой четыре", "3, ой четыре", "четыре"),
            ("порт8080, ой 9090.", "порт8080, ой 9090", "порт9090"),
            ("пять, вернее, десять", "пять, вернее, десять", "десять"),
            ("пять секунд, точнее, десять секунд", "пять секунд, точнее, десять секунд", "десять секунд"),
            ("порт8080, хотя нет, 9090", "порт8080, хотя нет, 9090", "порт9090"),
            ("в staging, хотя нет, в production", "в staging, хотя нет, в production", "в production"),
            ("три, нет, лучше четыре", "три, нет, лучше четыре", "четыре"),
            ("три, я имел в виду четыре", "три, я имел в виду четыре", "четыре"),
            ("три, нет, четыре", "три, нет, четыре", "четыре"),
            ("🙂 три, ой четыре", "три, ой четыре", "четыре"),
        ]
        for item in repairCases {
            let proposal = try TranscriptNormalizer.normalize(
                item.input, document: repairDocument, cleanup: false, suggestRepairs: true
            )
            XCTAssertEqual(proposal.text, item.input)
            XCTAssertTrue(proposal.edits.isEmpty)
            XCTAssertEqual(proposal.suggestions.count, 1, item.input)
            XCTAssertEqual(proposal.suggestions.first?.observed, item.observed)
            XCTAssertEqual(proposal.suggestions.first?.replacement, item.replacement)
        }
        let unicodeRepair = try TranscriptNormalizer.normalize(
            "🙂 три, ой четыре", document: repairDocument, suggestRepairs: true
        )
        XCTAssertEqual(unicodeRepair.suggestions.first?.start, 3) // UTF-16 offset after emoji and space.

        let rejectedRepairs = [
            "не три, хотя нет четыре",
            "удали Deployment хотя нет не удаляй",
            "три реплики хотя нет сначала проверим нагрузку",
            "версия 1.3, ой, 1.4",
            "3, ой 4/5",
            "-3, ой 4",
            "3, ой -4",
            "пять секунд, ой, десять минут",
            "три, ой, четыре, ой, пять",
            "три нет четыре",
        ]
        for input in rejectedRepairs {
            let proposal = try TranscriptNormalizer.normalize(
                input, document: repairDocument, suggestRepairs: true
            )
            XCTAssertEqual(proposal.text, input)
            XCTAssertTrue(proposal.suggestions.isEmpty, input)
        }
        let protectedNegation = try TranscriptNormalizer.normalize(
            "`не три, ой четыре`", document: repairDocument, suggestRepairs: true
        )
        XCTAssertTrue(protectedNegation.suggestions.isEmpty)

        let fuzzyDocument = DictionaryDocument(entries: [
            .init(id: "kubernetes", canonical: "Kubernetes", aliases: ["кубернетис"], suggestSimilar: true),
        ])
        let manyFuzzyMatches = Array(repeating: "kubernetez", count: 64).joined(separator: " ") + " три, ой четыре"
        let capped = try TranscriptNormalizer.normalize(
            manyFuzzyMatches, document: fuzzyDocument,
            suggestSimilar: true, suggestRepairs: true
        )
        XCTAssertEqual(capped.suggestions.count, 64)
        let oversizedRepairAnalysis = try TranscriptNormalizer.normalize(
            Array(repeating: "слово", count: 1_001).joined(separator: " ") + " три, ой четыре",
            document: repairDocument, suggestRepairs: true
        )
        XCTAssertTrue(oversizedRepairAnalysis.suggestions.isEmpty)
        XCTAssertTrue(oversizedRepairAnalysis.warnings.contains { $0.contains("Repair suggestions skipped") })

        let negatedRepair = try TranscriptNormalizer.normalize(
            "не три, ой четыре",
            document: repairDocument,
            suggestRepairs: true
        )
        XCTAssertTrue(negatedRepair.suggestions.isEmpty)

        let versionNumbers = try TranscriptNormalizer.normalize(
            "версия 1.3 ой 1.4",
            document: repairDocument,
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
            suggestSimilar: true
        )

        // The glued words are a separator variant of the multi-word canonical, so they
        // are replaced outright; nothing about them needs a fuzzy proposal.
        XCTAssertEqual(result.text, "Kubernetes kubernetez хельмн PostgreSQL database")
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

        let legacyURL = directory.appendingPathComponent("legacy.json")
        let legacyStore = DictionaryStore(url: legacyURL)
        let legacyBytes = Data(#"{"version":1,"revision":0,"entries":[{"id":"helm","canonical":"Helm","aliases":["хельм"],"profile":"devops","enabled":true,"suggestSimilar":false}]}"#.utf8)
        try legacyBytes.write(to: legacyURL)
        let legacy = try await legacyStore.load()
        XCTAssertNil(legacy.warning)
        XCTAssertEqual(legacy.document.entries, [.init(id: "helm", canonical: "Helm", aliases: ["хельм"])])
        let migrated = try await legacyStore.save(legacy.document, expected: legacy.sourceData)
        let migratedJSON = String(decoding: try XCTUnwrap(migrated.sourceData), as: UTF8.self)
        XCTAssertFalse(migratedJSON.contains("\"profile\""))

        let collisionURL = directory.appendingPathComponent("legacy-collision.json")
        let collisionStore = DictionaryStore(url: collisionURL)
        let legacyCollision = Data(#"{"version":1,"revision":0,"entries":[{"id":"one","canonical":"One","aliases":["shared"],"profile":"devops","enabled":true,"suggestSimilar":false},{"id":"two","canonical":"Two","aliases":["SHARED"],"profile":"infra","enabled":true,"suggestSimilar":false}]}"#.utf8)
        try legacyCollision.write(to: collisionURL)
        let collision = try await collisionStore.load()
        XCTAssertNotNil(collision.warning) // Former profile boundaries no longer permit conflicts.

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

    func testInstallIfMissingWritesOnceAndPreservesRevision() async throws {
        let (directory, url) = try temporaryURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictionaryStore(url: url)
        let seed = DictionaryDocument(revision: 66, entries: [
            .init(id: "helm", canonical: "Helm", aliases: ["хельм"]),
        ])
        let installed = try await store.installIfMissing(seed)
        XCTAssertTrue(installed)
        let snapshot = try await store.load()
        XCTAssertEqual(snapshot.document.revision, 66)
        XCTAssertEqual(snapshot.document.entries, seed.entries)
        let secondInstall = try await store.installIfMissing(seed)
        XCTAssertFalse(secondInstall)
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
