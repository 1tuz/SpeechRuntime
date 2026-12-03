import Foundation
import XCTest
@testable import SpeechTextTools

/// Tier 4 of the matcher: conservative Russian case forms against the existing
/// dictionary. These tests lock the guards that keep the tier from reshaping
/// ordinary speech: one ending per all-Cyrillic word, four-letter minimum,
/// three-letter remainder, trailing soft sign dropped on both sides, ambiguity
/// resolved to no replacement.
final class TranscriptStemMatchingTests: XCTestCase {
    private func normalize(_ text: String, _ entries: [DictionaryEntry]) throws -> String {
        try TranscriptNormalizer.normalize(text, document: DictionaryDocument(entries: entries)).text
    }

    /// The starter entries spelled out so a starter change cannot silently
    /// break these cases.
    private var starterEntries: [DictionaryEntry] {
        [
            .init(id: "helm", canonical: "Helm", aliases: ["хельм", "хелм"]),
            .init(id: "kubernetes", canonical: "Kubernetes",
                  aliases: ["губернетис", "кубернетис", "кубернетес"]),
            .init(id: "kubectl", canonical: "kubectl", aliases: ["кубектл", "куб контрол"]),
        ]
    }

    // 1. Inflected single words replace with the canonical term.
    func testInflectedSingleWordsMatchStarterAliases() throws {
        XCTAssertEqual(try normalize("Проверь хельмом, кубернетисе и кубектлом.", starterEntries),
                       "Проверь Helm, Kubernetes и kubectl.")
        XCTAssertEqual(try normalize("губернетисом", starterEntries), "Kubernetes")
    }

    // 2. An inflected multi-word phrase matches the whole alias, not its parts.
    func testInflectedMultiWordAliasMatchesWholePhrase() throws {
        let input = "Разверни кубом контролем и куба контрола в кластере"
        let result = try TranscriptNormalizer.normalize(
            input, document: DictionaryDocument(entries: starterEntries)
        )
        XCTAssertEqual(result.rawText, input)
        XCTAssertEqual(result.text, "Разверни kubectl и kubectl в кластере")
        XCTAssertEqual(result.edits.map(\.reason), ["dictionary alias", "dictionary alias"])
        XCTAssertEqual(result.edits.first?.from, "кубом контролем")
        XCTAssertEqual(result.edits.first?.to, "kubectl")
    }

    // 3. Ordinary Russian words and word forms never become terms.
    func testOrdinaryRussianWordsAreNeverReshaped() throws {
        let text = "В слове хельмовая нет замены: хельмн, каши, как"
        XCTAssertEqual(try normalize(text, starterEntries), text)
    }

    // 3. The stem tier does not extend to mixed-script words; the Cyrillic
    // spelling of the same alias still inflects and matches.
    func testMixedScriptInflectionIsNotStemMatched() throws {
        let entries = [DictionaryEntry(id: "idle", canonical: "idle", aliases: ["Айдл"])]
        XCTAssertEqual(try normalize("Включи Aйдлом", entries), "Включи Aйдлом")
        XCTAssertEqual(try normalize("включи айдлом", entries), "включи idle")
    }

    // 3. Cyrillic inflection never equals a Latin-only canonical: nothing
    // transliterates in the stem tier.
    func testCyrillicInflectionDoesNotMatchLatinCanonical() throws {
        let entries = [DictionaryEntry(id: "kubernetes", canonical: "Kubernetes", aliases: [])]
        XCTAssertEqual(try normalize("кубернетисом", entries), "кубернетисом")
    }

    // 4. Two enabled entries claiming one stem make the form ambiguous and it
    // is left alone; the exact forms still replace through the earlier tiers.
    func testAmbiguousStemAcrossEntriesIsLeftAlone() throws {
        let entries = [
            DictionaryEntry(id: "a", canonical: "AlphaOne", aliases: ["кубернетис"]),
            DictionaryEntry(id: "b", canonical: "BetaTwo", aliases: ["кубернетиса"]),
        ]
        XCTAssertEqual(try normalize("кубернетис и кубернетиса", entries), "AlphaOne и BetaTwo")
        XCTAssertEqual(try normalize("кубернетису", entries), "кубернетису")
    }

    // 4. Aliases of one entry sharing a stem («хельм» and «хелм» both stem to
    // «хелм») replace normally.
    func testAliasesOfOneEntrySharingAStemStillReplace() throws {
        let entries = [DictionaryEntry(id: "helm", canonical: "Helm", aliases: ["хельм", "хелм"])]
        XCTAssertEqual(try normalize("хельмом и хелмом", entries), "Helm и Helm")
    }

    // 5. Boundaries: three-letter words are never stemmed, a strip leaving two
    // letters is refused even though the surface form is four letters long.
    func testShortStemsAreNeverProducedOrMatched() throws {
        XCTAssertEqual(try normalize("куб и кубы", [
            DictionaryEntry(id: "kubectl", canonical: "kubectl", aliases: ["кубектл", "куб контрол"]),
        ]), "куб и кубы")
        XCTAssertEqual(try normalize("Ом и Омах", [
            DictionaryEntry(id: "ohm", canonical: "Ом", aliases: []),
        ]), "Ом и Омах")
    }
}
