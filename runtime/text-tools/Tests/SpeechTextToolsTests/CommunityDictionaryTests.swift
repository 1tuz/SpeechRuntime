import Foundation
import XCTest
@testable import SpeechTextTools

final class CommunityDictionaryTests: XCTestCase {
    func testPersonalRulesAndDisabledTermsHavePriority() throws {
        let local = DictionaryDocument(entries: [
            .init(id: "personal", canonical: "Helm", aliases: ["хельм"]),
            .init(id: "disabled", canonical: "Test", aliases: ["тест"], enabled: false)
        ])
        let remote = DictionaryDocument(revision: 1, entries: [
            .init(id: "a", canonical: "Helm2", aliases: ["хельм", "хелм2"], suggestSimilar: true),
            .init(id: "b", canonical: "Test", aliases: ["тэст"]),
            .init(id: "c", canonical: "Kubernetes", aliases: ["кубернетис"])
        ])
        let result = try CommunityDictionaryCache.merged(local: local, community: remote)
        XCTAssertEqual(Array(result.entries.prefix(2)), local.entries)
        XCTAssertEqual(result.entries.first { $0.canonical == "Helm2" }?.aliases, ["хелм2"])
        XCTAssertFalse(result.entries.first { $0.canonical == "Helm2" }!.suggestSimilar)
        XCTAssertFalse(result.entries.contains { $0.aliases.contains("тэст") })
        XCTAssertTrue(result.entries.contains { $0.canonical == "Kubernetes" })
        try result.validate()
    }
    func testAdditionalAliasForKnownCanonical() throws {
        let local = DictionaryDocument(entries: [.init(id: "local", canonical: "Helm", aliases: ["хельм"])])
        let community = DictionaryDocument(entries: [.init(id: "remote", canonical: "helm", aliases: ["хелм"])])
        let merged = try CommunityDictionaryCache.merged(local: local, community: community)
        XCTAssertEqual(merged.entries.count, 1)
        XCTAssertEqual(merged.entries[0].canonical, "Helm")
        XCTAssertEqual(merged.entries[0].aliases, ["хельм", "хелм"])
    }
    func testCacheRoundTripAndDisable() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("cache.json")
        let remote = DictionaryDocument(entries: [.init(id: "x", canonical: "PostgreSQL", aliases: ["постгрес кью эл"])])
        var cache = CommunityDictionaryCache(enabled: true, etag: "tag", document: remote)
        try cache.write(to: url)
        XCTAssertEqual(try CommunityDictionaryCache.read(from: url), cache)
        XCTAssertEqual(try CommunityDictionaryCache.effective(local: .init(), at: url).entries.count, 1)
        cache.enabled = false; try cache.write(to: url)
        XCTAssertTrue(try CommunityDictionaryCache.effective(local: .init(), at: url).entries.isEmpty)
    }
    func testInvalidPairsRejected() throws {
        XCTAssertThrowsError(try CommunityCorrection(source: "Helm", target: "helm"))
        XCTAssertThrowsError(try CommunityCorrection(source: "word\nother", target: "term"))
        let pair = try CommunityCorrection(source: "куб контрол", target: "kubectl")
        XCTAssertThrowsError(try CommunitySubmission(corrections: []))
        let batch = try CommunitySubmission(corrections: [pair])
        XCTAssertEqual(batch, try JSONDecoder().decode(CommunitySubmission.self, from: JSONEncoder().encode(batch)))
    }
    func testLabelsOnlyAtBoundaries() {
        let a = TranscriptFormattingSegment(rawText: "first", source: "system", streamID: "s", speakerID: "remote:1")
        let b = TranscriptFormattingSegment(rawText: "second", source: "system", streamID: "s", speakerID: "remote:1")
        let c = TranscriptFormattingSegment(rawText: "third", source: "system", streamID: "s", speakerID: "remote:2")
        XCTAssertTrue(TranscriptPresentation.needsLabel(previous: nil, current: a, separator: ""))
        XCTAssertFalse(TranscriptPresentation.needsLabel(previous: a, current: b, separator: " "))
        XCTAssertTrue(TranscriptPresentation.needsLabel(previous: a, current: b, separator: "\n\n"))
        XCTAssertTrue(TranscriptPresentation.needsLabel(previous: b, current: c, separator: " "))
    }
    func testShortTurnIsDiagnosticOnly() {
        let a = TranscriptFormattingSegment(rawText: "Okay", speechStartMs: 100, lastVoiceMs: 340)
        let b = TranscriptFormattingSegment(rawText: "Kubernetes", speechStartMs: 100, lastVoiceMs: 340)
        XCTAssertTrue(TranscriptPresentation.isShortLatinTurn(a))
        XCTAssertFalse(TranscriptPresentation.isShortLatinTurn(b))
        XCTAssertEqual(a.rawText, "Okay")
    }
}
