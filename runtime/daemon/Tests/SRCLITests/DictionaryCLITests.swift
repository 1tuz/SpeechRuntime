import Foundation
import SpeechTextTools
import XCTest
@testable import SRCLI

final class DictionaryCLITests: XCTestCase {
    func testHelpAndParserErrorsDoNotCreateOrModifyDictionary() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DictionaryCLITests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("dictionary.json")

        let help = try await DictionaryCLI.run(["--file", file.path, "--help"])
        XCTAssertTrue(help.contains("list"))
        XCTAssertTrue(help.contains("normalize"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        var missingRequiredOptionRejected = false
        do { _ = try await DictionaryCLI.run(["--file", file.path, "add"]) }
        catch { missingRequiredOptionRejected = true }
        XCTAssertTrue(missingRequiredOptionRejected)
        var obsoleteProfileRejected = false
        do { _ = try await DictionaryCLI.run(["--file", file.path, "add", "Kubernetes", "--profile", "devops"]) }
        catch { obsoleteProfileRejected = error.localizedDescription.contains("profiles are no longer supported") }
        XCTAssertTrue(obsoleteProfileRejected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testDictionaryCRUDAliasesAndFlagsRoundTripThroughFile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DictionaryCLIRoundTrip-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("dictionary.json")
        func run(_ arguments: [String]) async throws -> String {
            try await DictionaryCLI.run(["--file", file.path] + arguments)
        }

        _ = try await run(["add", "Kubernetes", "--id", "kubernetes",
                           "--alias", "кубернетис", "--alias", "губернетис"])
        _ = try await run(["update", "kubernetes", "--enabled", "false", "--suggest-similar", "true"])
        _ = try await run(["alias", "add", "kubernetes", "кубик"])
        _ = try await run(["alias", "remove", "kubernetes", "губернетис"])

        let listed = try await run(["list", "--json"])
        XCTAssertTrue(listed.contains("Kubernetes"))
        let snapshot = try await DictionaryStore(url: file).load()
        let entry = try XCTUnwrap(snapshot.document.entries.first { $0.id == "kubernetes" })
        XCTAssertFalse(entry.enabled)
        XCTAssertTrue(entry.suggestSimilar)
        XCTAssertTrue(entry.aliases.contains("кубернетис"))
        XCTAssertTrue(entry.aliases.contains("кубик"))
        XCTAssertFalse(entry.aliases.contains("губернетис"))

        _ = try await run(["remove", "kubernetes"])
        let removed = try await DictionaryStore(url: file).load()
        XCTAssertTrue(removed.document.entries.isEmpty)

        let legacyFile = directory.appendingPathComponent("legacy.json")
        let legacyBytes = Data(#"{"version":1,"revision":8,"entries":[{"id":"legacy-helm","canonical":"Helm","aliases":["хельм"],"profile":"devops","enabled":true,"suggestSimilar":false}]}"#.utf8)
        try legacyBytes.write(to: legacyFile)
        _ = try await DictionaryCLI.run(["--file", legacyFile.path, "list", "--json"])
        _ = try await DictionaryCLI.run(["--file", legacyFile.path, "update", "legacy-helm", "--enabled", "false"])
        let migratedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: legacyFile)) as? [String: Any])
        let migratedEntries = try XCTUnwrap(migratedJSON["entries"] as? [[String: Any]])
        XCTAssertNil(migratedEntries.first?["profile"])
    }

    func testNormalizePreservesRawAndRepairProposalsAndRejectsInvalidDictionary() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DictionaryCLINormalize-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("dictionary.json")
        func run(_ arguments: [String]) async throws -> String {
            try await DictionaryCLI.run(["--file", file.path] + arguments)
        }

        _ = try await run(["add", "Helm", "--id", "helm", "--alias", "хельм"])
        _ = try await run(["add", "Kubernetes", "--id", "kubernetes"])
        _ = try await run(["update", "kubernetes", "--suggest-similar", "true"])
        let raw = "Не удаляй Хельм; Kubernete; порт 8080, ой, 8081."
        let output = try await run(["normalize", "--text", raw, "--suggest-similar", "--suggest-repairs", "--json"])
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        XCTAssertEqual(result["raw_text"] as? String, raw)
        XCTAssertEqual(result["text"] as? String, "Не удаляй Helm; Kubernete; порт 8080, ой, 8081.")
        let suggestions = try XCTUnwrap(result["suggestions"] as? [[String: Any]])
        let fuzzy = try XCTUnwrap(suggestions.first { $0["observed"] as? String == "Kubernete" })
        XCTAssertEqual(fuzzy["replacement"] as? String, "Kubernetes")
        let repair = try XCTUnwrap(suggestions.first { $0["observed"] as? String == "порт 8080, ой, 8081" })
        XCTAssertEqual(repair["replacement"] as? String, "порт 8081")
        let repairStart = try XCTUnwrap(repair["start"] as? Int)
        let repairLength = try XCTUnwrap(repair["length"] as? Int)
        XCTAssertEqual((raw as NSString).substring(with: NSRange(location: repairStart, length: repairLength)), "порт 8080, ой, 8081")

        let invalidFile = directory.appendingPathComponent("invalid.json")
        let invalidBytes = Data("{not valid json".utf8)
        try invalidBytes.write(to: invalidFile)
        var invalidRejected = false
        do {
            _ = try await DictionaryCLI.run(["--file", invalidFile.path, "normalize", "--text", raw])
        } catch { invalidRejected = true }
        XCTAssertTrue(invalidRejected)
        XCTAssertEqual(try Data(contentsOf: invalidFile), invalidBytes)
    }

    func testLintAdvisesWithoutFailingAndAliasesAreAddedInBulk() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DictionaryCLILint-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("dictionary.json")
        func run(_ arguments: [String]) async throws -> String {
            try await DictionaryCLI.run(["--file", file.path] + arguments)
        }

        _ = try await run(["add", "StatefullSet", "--id", "sfs", "--alias", "Statful set"])
        _ = try await run(["add", "Haproxy", "--id", "haproxy"])
        _ = try await run(["alias", "add", "haproxy", "хапрокси", "ха-прокси", "-хелм-"])
        _ = try await run(["alias", "remove", "haproxy", "ха-прокси"])

        let validated = try await run(["validate"])
        XCTAssertTrue(validated.hasPrefix("valid revision=4 entries=2"), validated)
        XCTAssertTrue(validated.contains("warning: «StatefullSet» may be a misspelling of «StatefulSet»"), validated)
        XCTAssertTrue(validated.contains("hint: «Haproxy» is usually written «HAProxy»"), validated)
        XCTAssertTrue(validated.contains("warning: «-хелм-» can never match"), validated)

        let lint = try await run(["lint"])
        XCTAssertTrue(lint.contains("warning: «-хелм-» can never match"), lint)
        let json = try await run(["lint", "--json"])
        let issues = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
        XCTAssertTrue(issues.contains { $0["code"] as? String == "capitalization" && ($0["entry_ids"] as? [String]) == ["haproxy"] }, json)

        let snapshot = try await DictionaryStore(url: file).load()
        let entry = try XCTUnwrap(snapshot.document.entries.first { $0.id == "haproxy" })
        XCTAssertEqual(entry.aliases, ["хапрокси", "-хелм-"])
    }
}
