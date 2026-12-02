#if os(macOS)
import Foundation
import SpeechTextTools

/// A reviewed correction is saved as one exact alias, never a fuzzy rule.
/// Ranges are UTF-16, as used by NSTextView. Check the selection again after
/// awaiting persistence: live transcription may have appended text meanwhile.
struct LiveTranscriptCorrection {
    let original: String
    let replacement: String
    let range: NSRange
    private let source: String

    init(text: String, range: NSRange, replacement: String) throws {
        guard range.length > 0, let swiftRange = Range(range, in: text) else {
            throw Failure.invalidSelection
        }
        let original = String(text[swiftRange])
        let replacement = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard original == original.trimmingCharacters(in: .whitespacesAndNewlines),
              !original.isEmpty, !replacement.isEmpty else { throw Failure.invalidSelection }
        self.original = original
        self.replacement = replacement
        self.range = range
        self.source = text
    }

    /// Returns nil if the selection was edited while the save was in progress.
    func applying(to text: String) -> String? {
        guard let range = Range(range, in: text), text[range] == original else { return nil }
        var result = text
        result.replaceSubrange(range, with: replacement)
        return result
    }

    /// Optimistic compare-and-save protects unsaved or external dictionary edits.
    /// A replacement that already exists — as a canonical spelling or as a variant
    /// of one — joins that entry instead of creating a conflicting one.
    func save(store: DictionaryStore = DictionaryStore()) async throws {
        let snapshot = try await store.load(createIfMissing: true)
        guard snapshot.warning == nil else { throw Failure.invalidDictionary }
        var document = snapshot.document
        let originalKey = Self.key(original)
        let replacementKey = Self.key(replacement)
        guard originalKey != replacementKey else { throw Failure.sameTerm }
        let target: String
        if let index = document.entries.firstIndex(where: { $0.enabled && Self.key($0.canonical) == replacementKey })
            ?? document.entries.firstIndex(where: { $0.enabled && $0.aliases.contains { Self.key($0) == replacementKey } }) {
            // The selection already spells the term; there is nothing to teach.
            guard originalKey != Self.key(document.entries[index].canonical) else { throw Failure.sameTerm }
            if !document.entries[index].aliases.contains(where: { Self.key($0) == originalKey }) {
                document.entries[index].aliases.append(original)
            }
            target = document.entries[index].canonical
        } else {
            document.entries.append(DictionaryEntry(id: UUID().uuidString, canonical: replacement, aliases: [original]))
            target = replacement
        }
        try document.validate()
        let preview = try TranscriptNormalizer.normalize(source, document: document, cleanup: false)
        guard preview.edits.contains(where: {
            $0.start == range.location && $0.length == range.length && $0.to == target
        }) else { throw Failure.unmatchedSelection }
        _ = try await store.save(document, expected: snapshot.sourceData)
    }

    private static func key(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    enum Failure: LocalizedError {
        case invalidSelection, invalidDictionary, sameTerm, unmatchedSelection
        var errorDescription: String? {
            switch self {
            case .invalidSelection: return L("live.correction.error.invalidSelection")
            case .invalidDictionary: return L("live.correction.error.invalidDictionary")
            case .sameTerm: return L("live.correction.error.sameTerm")
            case .unmatchedSelection: return L("live.correction.error.unmatchedSelection")
            }
        }
    }
}
#endif
