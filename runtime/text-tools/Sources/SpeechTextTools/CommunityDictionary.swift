import Foundation

/// A separate published snapshot; never overwrites the user's editable dictionary.
/// The application and daemon read the same atomic file. No network I/O occurs in ASR.
public struct CommunityDictionaryCache: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var etag: String?
    public var document: DictionaryDocument?
    public var checkedAt: Date?

    public init(enabled: Bool = false, etag: String? = nil, document: DictionaryDocument? = nil, checkedAt: Date? = nil) {
        self.enabled = enabled; self.etag = etag; self.document = document; self.checkedAt = checkedAt
    }

    public static let maximumBytes = DictionaryStore.maximumBytes
    public static var defaultURL: URL {
        DictionaryStore.defaultURL.deletingLastPathComponent().appendingPathComponent("community-dictionary-cache.json")
    }

    public static func read(from url: URL = defaultURL) throws -> Self {
        guard FileManager.default.fileExists(atPath: url.path) else { return Self() }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw DictionaryError.unsafeFile }
        guard (values.fileSize ?? Self.maximumBytes + 1) <= Self.maximumBytes else { throw DictionaryError.tooLarge }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: Self.maximumBytes + 1) ?? Data()
        guard data.count <= Self.maximumBytes else { throw DictionaryError.tooLarge }
        let value = try JSONDecoder().decode(Self.self, from: data)
        try value.document?.validate()
        return value
    }

    public func write(to url: URL = Self.defaultURL) throws {
        try document?.validate()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        guard data.count <= Self.maximumBytes else { throw DictionaryError.tooLarge }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    /// Local entries, including explicitly disabled entries, reserve their terms.
    /// A remote entry can never introduce fuzzy matching or override a local rule.
    /// Respect the same bounded limits as the editable dictionary.
    public static func merged(local: DictionaryDocument, community: DictionaryDocument?) throws -> DictionaryDocument {
        try local.validate()
        guard let community else { return local }
        try community.validate()
        var result = local
        var occupied = Set(local.entries.flatMap { [$0.canonical] + $0.aliases }.map(DictionaryDocument.key))
        var usedIDs = Set(local.entries.map(\.id))
        var count = local.entries.reduce(0) { $0 + 1 + $1.aliases.count }
        for entry in community.entries.sorted(by: { $0.id < $1.id }) where entry.enabled {
            let canonicalKey = DictionaryDocument.key(entry.canonical)
            let sameCanonical = result.entries.firstIndex {
                $0.enabled && DictionaryDocument.key($0.canonical) == canonicalKey
            }
            // An explicitly disabled personal spelling or a canonical that
            // belongs to another local rule cannot be reintroduced remotely.
            if occupied.contains(canonicalKey) && sameCanonical == nil { continue }
            var aliases: [String] = []
            var seen = Set([canonicalKey])
            for alias in entry.aliases {
                let key = DictionaryDocument.key(alias)
                if !occupied.contains(key), seen.insert(key).inserted { aliases.append(alias) }
            }
            guard !aliases.isEmpty else { continue }
            if let index = sameCanonical {
                guard count + aliases.count <= DictionaryDocument.maximumTerms else { continue }
                // Do not turn a remote alias into a fuzzy suggestion via a
                // personal rule whose fuzzy option is enabled. Keep such a
                // rule completely local instead.
                guard !result.entries[index].suggestSimilar else { continue }
                result.entries[index].aliases.append(contentsOf: aliases)
                count += aliases.count; occupied.formUnion(seen)
                continue
            }
            guard count + aliases.count + 1 <= DictionaryDocument.maximumTerms,
                  result.entries.count < DictionaryDocument.maximumEntries else { continue }
            var id = "community-" + entry.id
            if id.count > 64 || usedIDs.contains(id) {
                // No random IDs: identical input produces identical output.
                var index = result.entries.count
                repeat { id = "community-generated-\(index)"; index += 1 } while usedIDs.contains(id)
            }
            result.entries.append(DictionaryEntry(id: id, canonical: entry.canonical, aliases: aliases,
                                                  enabled: true, suggestSimilar: false))
            usedIDs.insert(id); occupied.formUnion(seen); count += aliases.count + 1
        }
        try result.validate()
        return result
    }

    public static func effective(local: DictionaryDocument, at url: URL = defaultURL) throws -> DictionaryDocument {
        let cached = try read(from: url)
        return try merged(local: local, community: cached.enabled ? cached.document : nil)
    }
}

/// Data permitted in a public contribution. Deliberately excludes audio, source
/// transcript, surrounding text, device identifier, and ASR logs.
public struct CommunityCorrection: Codable, Hashable, Sendable {
    public let source: String
    public let target: String
    public init(source: String, target: String) throws {
        let source = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = target.trimmingCharacters(in: .whitespacesAndNewlines)
        try DictionaryDocument(entries: [.init(id: "candidate", canonical: target, aliases: [source])]).validate()
        guard DictionaryDocument.key(source) != DictionaryDocument.key(target) else {
            throw DictionaryError.invalid("source and target are equivalent")
        }
        self.source = source; self.target = target
    }
}

public struct CommunitySubmission: Codable, Equatable, Sendable {
    public let schema: Int
    public let batchID: UUID
    public let corrections: [CommunityCorrection]
    public init(batchID: UUID = UUID(), corrections: [CommunityCorrection]) throws {
        guard !corrections.isEmpty, corrections.count <= 25 else {
            throw DictionaryError.invalid("a contribution must contain 1–25 pairs")
        }
        self.schema = 1; self.batchID = batchID; self.corrections = corrections
    }
    public var title: String { "[dictionary] \(batchID.uuidString.lowercased())" }
}
