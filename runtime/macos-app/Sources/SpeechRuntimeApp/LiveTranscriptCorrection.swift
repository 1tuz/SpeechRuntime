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
    func save(store: DictionaryStore = DictionaryStore()) async throws {
        let snapshot = try await store.load(createIfMissing: true)
        guard snapshot.warning == nil else { throw Failure.invalidDictionary }
        var document = snapshot.document
        let originalKey = Self.key(original)
        let replacementKey = Self.key(replacement)
        guard originalKey != replacementKey else { throw Failure.sameTerm }
        if let index = document.entries.firstIndex(where: { $0.enabled && Self.key($0.canonical) == replacementKey }) {
            if !document.entries[index].aliases.contains(where: { Self.key($0) == originalKey }) {
                document.entries[index].aliases.append(original)
            }
        } else {
            document.entries.append(DictionaryEntry(id: UUID().uuidString, canonical: replacement, aliases: [original]))
        }
        try document.validate()
        let preview = try TranscriptNormalizer.normalize(source, document: document, cleanup: false)
        guard preview.edits.contains(where: {
            $0.start == range.location && $0.length == range.length && $0.to == replacement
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
            case .invalidSelection: return "Select a word or phrase without surrounding whitespace and enter a replacement."
            case .invalidDictionary: return "The dictionary is invalid or unreadable; it was not changed."
            case .sameTerm: return "The selected text and replacement are equivalent for dictionary matching."
            case .unmatchedSelection: return "Select complete words without punctuation; this rule cannot match the selected text."
            }
        }
    }
}
#endif
