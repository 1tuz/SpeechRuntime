import Foundation
import XCTest
@testable import SpeechTextTools

final class DictionaryRelaxedMatchingTests: XCTestCase {
    private func normalize(_ text: String, _ entries: [DictionaryEntry]) throws -> String {
        try TranscriptNormalizer.normalize(text, document: DictionaryDocument(entries: entries)).text
    }

    func testSpacesHyphensAndGluedFormsAreOneVariant() throws {
        let document = DictionaryDocument(entries: [
            .init(id: "daemonset", canonical: "DaemonSet", aliases: ["Демонсет", "Демон Сет"]),
            .init(id: "anti-idle", canonical: "anti-idle", aliases: ["Анти Айдол"]),
        ])
        let result = try TranscriptNormalizer.normalize(
            "перезапусти демон-сет, демон сет и демонсет; включи анти-айдол и anti idle", document: document
        )
        XCTAssertEqual(result.text, "перезапусти DaemonSet, DaemonSet и DaemonSet; включи anti-idle и anti-idle")
        XCTAssertEqual(result.edits.map(\.reason), Array(repeating: "dictionary alias", count: 5))

        // Words of one term glued together are a separator variant too.
        let database = DictionaryDocument(entries: [.init(id: "database", canonical: "PostgreSQL database", aliases: [])])
        XCTAssertEqual(try normalize("PostgreSQLdatabase", database.entries), "PostgreSQL database")
    }

    func testAmbiguousRelaxedFormIsLeftAlone() throws {
        let document = DictionaryDocument(entries: [
            .init(id: "a", canonical: "StatfullSet", aliases: ["Stat ful-set"]),
            .init(id: "b", canonical: "StatefullSet", aliases: ["Statful set"]),
        ])
        // The exact alias still wins; the hyphenated form is claimed by both entries.
        XCTAssertEqual(try normalize("Statful set statful-set", document.entries), "StatefullSet statful-set")
    }

    func testPunctuationAndLineBreaksStillSeparatePhrases() throws {
        let entries = [DictionaryEntry(id: "d", canonical: "DaemonSet", aliases: ["Демонсет"])]
        XCTAssertEqual(try normalize("демон, сет демон - сет демон\nсет демон/сет", entries),
                       "демон, сет демон - сет демон\nсет демон/сет")
    }

    func testYoIsFolded() throws {
        let entries = [DictionaryEntry(id: "k", canonical: "Kubernetes", aliases: ["кубернетес"])]
        XCTAssertEqual(try normalize("кубернетёс", entries), "Kubernetes")
    }

    func testMixedScriptWordMatchesButPlainRussianWordDoesNot() throws {
        let entries = [
            DictionaryEntry(id: "idle", canonical: "idle", aliases: ["Айдл"]),
            DictionaryEntry(id: "kubernetes", canonical: "Kubernetes", aliases: []),
        ]
        XCTAssertEqual(try normalize("Aйдл и Kубернетес", entries), "idle и Kubernetes")
        // Transliteration is not matching: an ordinary Russian word stays as is.
        XCTAssertEqual(try normalize("кубернетес", entries), "кубернетес")
        // A Russian word next to an English one is ordinary speech, not a corrupted word.
        XCTAssertEqual(try normalize("Kubernetes кластер и хельм кластер", entries), "Kubernetes кластер и хельм кластер")
    }

    func testLongestMatchStillWins() throws {
        let entries = [
            DictionaryEntry(id: "anti", canonical: "anti-idle", aliases: ["Анти Айдол"]),
            DictionaryEntry(id: "idle", canonical: "idle", aliases: ["Айдл", "Айдол"]),
        ]
        XCTAssertEqual(try normalize("анти-айдол анти айдол айдол", entries), "anti-idle anti-idle idle")
    }

    func testMatchableTerm() {
        for term in ["демон сет", "демон-сет", "CI/CD", ".NET", "C++", "хельм"] {
            XCTAssertTrue(TranscriptNormalizer.isMatchableTerm(term), term)
        }
        for term in ["-хелм-", "хелм,", "хельм, хелм", "(кубернетис)", "демон\nсет", ""] {
            XCTAssertFalse(TranscriptNormalizer.isMatchableTerm(term), term)
        }
    }

    func testConflictNamesBothEntries() {
        let document = DictionaryDocument(entries: [
            .init(id: "one", canonical: "Kafka", aliases: ["кафка"]),
            .init(id: "two", canonical: "кафка", aliases: []),
        ])
        XCTAssertThrowsError(try document.validate()) { error in
            XCTAssertTrue("\(error)".contains("«кафка» (one) and «кафка» (two)"), "\(error)")
        }
    }
}

final class DictionaryLintTests: XCTestCase {
    func testFindsLikelyMisspellingsAndNearDuplicates() {
        let document = DictionaryDocument(entries: [
            .init(id: "a", canonical: "StatfullSet", aliases: ["Stat ful-set"]),
            .init(id: "b", canonical: "StatefullSet", aliases: ["Statful set"]),
            .init(id: "c", canonical: "DemonSet", aliases: ["демонсет"]),
            .init(id: "d", canonical: "Haproxy", aliases: ["хапрокси"]),
            .init(id: "e", canonical: "KubeProxy", aliases: []),
            .init(id: "f", canonical: "Helm", aliases: ["helm", "хельм", "Хельм", "хельм, хелм", "-хелм-"]),
        ])
        let issues = DictionaryLint.issues(in: document)

        XCTAssertEqual(issues.filter { $0.code == .unusualSpelling }.map(\.suggestion),
                       ["StatefulSet", "StatefulSet", "DaemonSet", "kube-proxy"])
        XCTAssertEqual(issues.filter { $0.code == .capitalization }.map(\.terms), [["Haproxy", "HAProxy"]])
        XCTAssertEqual(issues.filter { $0.code == .nearDuplicateCanonical }.map(\.entryIDs), [["a", "b"]])
        XCTAssertEqual(issues.filter { $0.code == .separatorCollision }.map(\.terms), [["Stat ful-set", "Statful set"]])
        XCTAssertEqual(issues.filter { $0.code == .unreachableTerm }.map(\.terms), [["-хелм-"], ["хельм, хелм"]])
        XCTAssertEqual(issues.filter { $0.code == .duplicateTerm }.map(\.terms), [["Helm", "helm"], ["хельм", "Хельм"]])
        XCTAssertTrue(issues.allSatisfy { !$0.message.isEmpty })
        XCTAssertEqual(Set(issues.filter { $0.severity == .hint }.map(\.code)), [.capitalization, .duplicateTerm])
    }

    func testPhraseOverlapSuggestsTheMissingVariant() {
        let document = DictionaryDocument(entries: [
            .init(id: "anti", canonical: "anti-idle", aliases: ["Анти Айдол"]),
            .init(id: "idle", canonical: "idle", aliases: ["Айдл", "Айдол"]),
        ])
        let issues = DictionaryLint.issues(in: document, knownSpellings: [])
        XCTAssertEqual(issues.map(\.code), [.phraseOverlap])
        XCTAssertEqual(issues.first?.suggestion, "Анти Айдл")
        XCTAssertEqual(issues.first?.entryIDs, ["anti", "idle"])
    }

    func testHealthyDictionaryHasNoIssues() {
        let document = DictionaryDocument(entries: [
            .init(id: "helm", canonical: "Helm", aliases: ["хельм", "хелм"]),
            .init(id: "kubernetes", canonical: "Kubernetes", aliases: ["губернетис", "кубернетис", "кубернетес"]),
            .init(id: "statefulset", canonical: "StatefulSet", aliases: ["стейтфул сет"]),
            .init(id: "daemonset", canonical: "DaemonSet", aliases: ["Демонсет", "Демон Сет"]),
            .init(id: "haproxy", canonical: "HAProxy", aliases: ["Ха-прокси", "Хапрокси"]),
            .init(id: "idle", canonical: "idle", aliases: ["Айдл"]),
            .init(id: "anti-idle", canonical: "anti-idle", aliases: ["Анти Айдол", "Анти Айдл"]),
        ])
        XCTAssertEqual(DictionaryLint.issues(in: document), [])
    }
}
