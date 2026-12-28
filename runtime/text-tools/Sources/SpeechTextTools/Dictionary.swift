import Foundation

public struct DictionaryEntry: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var canonical: String
    public var aliases: [String]
    public var enabled: Bool
    public var suggestSimilar: Bool
    public var reviewOnly: Bool?

    public init(id: String, canonical: String, aliases: [String], enabled: Bool = true, suggestSimilar: Bool = false) {
        self.id = id; self.canonical = canonical; self.aliases = aliases
        self.enabled = enabled; self.suggestSimilar = suggestSimilar
    }
}

public struct DictionaryDocument: Codable, Equatable, Sendable {
    public static let maximumEntries = 5_000
    public static let maximumTerms = 5_000
    public var version: Int
    public var revision: Int
    public var entries: [DictionaryEntry]

    public init(version: Int = 1, revision: Int = 0, entries: [DictionaryEntry] = []) {
        self.version = version; self.revision = revision; self.entries = entries
    }

    public static var starter: Self {
        Self(entries: [
            .init(id: "helm", canonical: "Helm", aliases: ["хельм", "хелм"]),
            .init(id: "kubernetes", canonical: "Kubernetes", aliases: ["губернетис", "кубернетис", "кубернетес"]),
            .init(id: "kubectl", canonical: "kubectl", aliases: ["кубектл", "куб контрол"]),
        ])
    }

    public func validate() throws {
        guard version == 1 else { throw DictionaryError.invalid("unsupported schema version \(version)") }
        guard revision >= 0 else { throw DictionaryError.invalid("revision must be non-negative") }
        guard entries.count <= Self.maximumEntries else { throw DictionaryError.invalid("at most \(Self.maximumEntries) entries are allowed") }
        var ids = Set<String>()
        var terms: [String: (id: String, term: String)] = [:]
        var termCount = 0
        for entry in entries {
            guard !entry.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, entry.id.count <= 64, ids.insert(entry.id).inserted else { throw DictionaryError.invalid("entry IDs must be unique, non-blank, and at most 64 characters") }
            guard Self.validTerm(entry.canonical) else { throw DictionaryError.invalid("canonical terms must contain 1–200 characters, at most 7 words, and no control characters") }
            for alias in entry.aliases {
                guard Self.validTerm(alias) else { throw DictionaryError.invalid("aliases must contain 1–200 characters, at most 7 words, and no control characters") }
            }
            for term in [entry.canonical] + entry.aliases {
                termCount += 1
                guard termCount <= Self.maximumTerms else { throw DictionaryError.invalid("at most \(Self.maximumTerms) terms are allowed") }
                if entry.enabled {
                    let key = Self.key(term)
                    guard !key.isEmpty else { throw DictionaryError.invalid("terms must contain a letter or digit") }
                    guard term.unicodeScalars.contains(where: { $0.properties.isAlphabetic || $0.properties.numericType != nil }) else { throw DictionaryError.invalid("terms must contain a letter or digit") }
                    if let owner = terms[key], owner.id != entry.id {
                        throw DictionaryError.invalid("conflicting terms across dictionary entries: «\(owner.term)» (\(owner.id)) and «\(term)» (\(entry.id))")
                    }
                    terms[key] = (entry.id, term)
                }
            }
        }
    }

    static func key(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ").precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func validTerm(_ value: String) -> Bool {
        value == value.trimmingCharacters(in: .whitespacesAndNewlines) &&
        !value.isEmpty &&
        value.count <= 200 && value.split(whereSeparator: \.isWhitespace).count <= 7 &&
        !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }) &&
        value.unicodeScalars.contains(where: { $0.properties.isAlphabetic || $0.properties.numericType != nil })
    }
}

public enum DictionaryError: Error, LocalizedError {
    case invalid(String), changed, unsafeFile, tooLarge, busy, io(String)
    public var errorDescription: String? {
        switch self {
        case .invalid(let s): return "Invalid dictionary: \(s)"
        case .changed: return "Dictionary changed since it was loaded; reload before saving."
        case .unsafeFile: return "Dictionary path must be a regular, non-symlink file."
        case .tooLarge: return "Dictionary exceeds the 4 MiB limit."
        case .busy: return "Another dictionary operation is in progress."
        case .io(let s): return "Dictionary I/O failed: \(s)"
        }
    }
}

public struct DictionarySnapshot: Sendable {
    public let document: DictionaryDocument
    public let sourceData: Data?
    public let warning: String?
    public init(document: DictionaryDocument, sourceData: Data?, warning: String? = nil) {
        self.document = document; self.sourceData = sourceData; self.warning = warning
    }
}
