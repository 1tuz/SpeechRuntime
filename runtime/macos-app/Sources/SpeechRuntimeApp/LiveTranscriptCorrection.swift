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
    private let originalTerm: String
    private let canonicalReplacement: String
    private let leadingPunctuation: String
    private let trailingPunctuation: String

    var dictionarySource: String { originalTerm }
    var dictionaryTarget: String { canonicalReplacement }

    init(text: String, range: NSRange, replacement: String) throws {
        guard range.length > 0, let swiftRange = Range(range, in: text) else {
            throw Failure.invalidSelection
        }
        let original = String(text[swiftRange])
        guard let sourceParts = Self.termParts(in: original),
              let replacementParts = Self.termParts(in: replacement.trimmingCharacters(in: .whitespacesAndNewlines)),
              TranscriptNormalizer.isMatchableTerm(replacementParts.term) else {
            throw Failure.invalidSelection
        }
        guard original == original.trimmingCharacters(in: .whitespacesAndNewlines),
              !original.isEmpty else { throw Failure.invalidSelection }
        self.original = original
        self.canonicalReplacement = replacementParts.term
        self.range = range
        self.source = text
        self.originalTerm = sourceParts.term
        self.leadingPunctuation = sourceParts.leading
        self.trailingPunctuation = sourceParts.trailing
        self.replacement = sourceParts.leading + replacementParts.term + sourceParts.trailing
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
        let originalKey = Self.key(originalTerm)
        let replacementKey = Self.key(canonicalReplacement)
        guard originalKey != replacementKey else { throw Failure.sameTerm }
        let target: String
        if let index = document.entries.firstIndex(where: { $0.enabled && Self.key($0.canonical) == replacementKey })
            ?? document.entries.firstIndex(where: { $0.enabled && $0.aliases.contains { Self.key($0) == replacementKey } }) {
            // The selection already spells the term; there is nothing to teach.
            guard originalKey != Self.key(document.entries[index].canonical) else { throw Failure.sameTerm }
            if !document.entries[index].aliases.contains(where: { Self.key($0) == originalKey }) {
                document.entries[index].aliases.append(originalTerm)
            }
            target = document.entries[index].canonical
        } else {
            document.entries.append(DictionaryEntry(id: UUID().uuidString, canonical: canonicalReplacement, aliases: [originalTerm]))
            target = canonicalReplacement
        }
        try document.validate()
        let preview = try TranscriptNormalizer.normalize(source, document: document, cleanup: false)
        let termRange = NSRange(location: range.location + (leadingPunctuation as NSString).length,
                                length: (originalTerm as NSString).length)
        guard preview.edits.contains(where: {
            $0.start == termRange.location && $0.length == termRange.length && $0.to == target
        }) else { throw Failure.unmatchedSelection }
        _ = try await store.save(document, expected: snapshot.sourceData)
    }

    private static func key(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    /// Outer punctuation belongs to transcript formatting, not to a dictionary
    /// term. Keep it around the replacement while saving only the complete words.
    private static func termParts(in value: String) -> (term: String, leading: String, trailing: String)? {
        var lower = value.startIndex
        var upper = value.endIndex
        func isPunctuation(_ character: Character) -> Bool {
            !character.unicodeScalars.isEmpty && character.unicodeScalars.allSatisfy {
                CharacterSet.punctuationCharacters.contains($0)
            }
        }
        while lower < upper, isPunctuation(value[lower]) { lower = value.index(after: lower) }
        while lower < upper {
            let previous = value.index(before: upper)
            guard isPunctuation(value[previous]) else { break }
            upper = previous
        }
        let term = String(value[lower..<upper])
        guard !term.isEmpty else { return nil }
        return (term, String(value[..<lower]), String(value[upper...]))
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
