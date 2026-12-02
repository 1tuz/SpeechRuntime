import Foundation

/// An advisory finding about a dictionary document. Issues never block saving
/// and never change normalization; clients decide how to present them.
public struct DictionaryIssue: Equatable, Sendable, Codable, Identifiable {
    public enum Severity: String, Equatable, Sendable, Codable {
        /// Likely a mistake that produces wrong or missing replacements.
        case warning
        /// A possible improvement; the dictionary works as it is.
        case hint
    }

    public enum Code: String, Equatable, Sendable, Codable {
        /// Two entries have canonical spellings within two edits of each other.
        case nearDuplicateCanonical
        /// A canonical spelling is within two edits of a verified term spelling.
        case unusualSpelling
        /// A canonical spelling differs from the verified term spelling only by letter case.
        case capitalization
        /// A term contains characters the tokenizer can never match, such as commas.
        case unreachableTerm
        /// Terms of two entries coincide once spaces and hyphens are ignored;
        /// that form is then replaced by neither entry.
        case separatorCollision
        /// A phrase of one entry contains a variant of another entry,
        /// so the phrase is corrected only partially.
        case phraseOverlap
        /// The same term is listed twice in one entry, differing only by case or spacing.
        case duplicateTerm
    }

    public let code: Code
    public let severity: Severity
    public let entryIDs: [String]
    /// The terms involved, in the order the message mentions them.
    public let terms: [String]
    /// A concrete spelling or addition that resolves the finding, when one exists.
    public let suggestion: String?

    public init(code: Code, severity: Severity, entryIDs: [String], terms: [String], suggestion: String? = nil) {
        self.code = code; self.severity = severity; self.entryIDs = entryIDs
        self.terms = terms; self.suggestion = suggestion
    }

    public var id: String {
        "\(code.rawValue)|\(entryIDs.joined(separator: ","))|\(terms.joined(separator: "\u{1F}"))|\(suggestion ?? "")"
    }

    func t(_ position: Int) -> String { terms[position] }

    /// English explanation for command-line clients; the app localizes by `code`.
    public var message: String {
        switch code {
        case .nearDuplicateCanonical:
            return "«\(t(0))» and «\(t(1))» are nearly identical and may be the same term"
                + (suggestion.map { "; keep «\($0)»" } ?? "")
        case .unusualSpelling:
            return "«\(t(0))» may be a misspelling of «\(t(1))»"
        case .capitalization:
            return "«\(t(0))» is usually written «\(t(1))»"
        case .unreachableTerm:
            return "«\(t(0))» can never match: a term must be whole words separated by single spaces"
        case .separatorCollision:
            return "«\(t(0))» and «\(t(1))» coincide when spaces and hyphens are ignored; that form is replaced by neither"
        case .phraseOverlap:
            return "«\(t(0))» contains «\(t(1))», a variant of «\(t(2))»; add «\(suggestion ?? "")» so the phrase is not corrected partially"
        case .duplicateTerm:
            return "«\(t(1))» repeats «\(t(0))»; matching ignores letter case"
        }
    }
}
