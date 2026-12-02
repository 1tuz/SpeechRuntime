import Foundation

/// Advisory checks over a dictionary document. Nothing here changes what
/// normalization does; every finding is something the user may fix or ignore.
public enum DictionaryLint {
    /// `knownSpellings` are verified canonical spellings. A canonical is reported
    /// only when a known spelling is at most two edits away, so an unknown but
    /// correct term produces no issue.
    public static func issues(in document: DictionaryDocument, knownSpellings: [String] = KnownSpellings.all) -> [DictionaryIssue] {
        let entries = document.entries
        var issues: [DictionaryIssue] = []

        // Repeated terms inside one entry and terms the tokenizer can never match.
        for entry in entries {
            var seen: [String: String] = [:]
            for term in [entry.canonical] + entry.aliases {
                let exact = DictionaryDocument.key(term)
                guard !exact.isEmpty else { continue }
                if let first = seen[exact] {
                    issues.append(DictionaryIssue(code: .duplicateTerm, severity: .hint, entryIDs: [entry.id], terms: [first, term]))
                } else { seen[exact] = term }
                if !TranscriptNormalizer.isMatchableTerm(term) {
                    issues.append(DictionaryIssue(code: .unreachableTerm, severity: .warning, entryIDs: [entry.id], terms: [term]))
                }
            }
        }

        // Disabled entries take no part in matching, so only enabled ones can collide.
        let active = entries.filter(\.enabled).flatMap { entry in
            ([entry.canonical] + entry.aliases).map { (entry: entry, term: $0, exact: DictionaryDocument.key($0)) }
        }

        var byRelaxed: [String: [(entry: DictionaryEntry, term: String)]] = [:]
        for item in active { byRelaxed[TranscriptNormalizer.relaxedKey(item.term), default: []].append((item.entry, item.term)) }
        var reportedPairs = Set<Set<String>>()
        for bucket in byRelaxed.values {
            for i in bucket.indices {
                for j in bucket.indices where j > i && bucket[i].entry.id != bucket[j].entry.id {
                    if reportedPairs.insert([bucket[i].entry.id, bucket[j].entry.id]).inserted {
                        issues.append(DictionaryIssue(code: .separatorCollision, severity: .warning,
                                                      entryIDs: [bucket[i].entry.id, bucket[j].entry.id],
                                                      terms: [bucket[i].term, bucket[j].term]))
                    }
                }
            }
        }

        // Canonical spellings against the verified list.
        let known: [(spelling: String, key: String, characters: [Character])] = knownSpellings.map {
            let key = DictionaryDocument.key($0)
            return ($0, key, Array(key))
        }
        var officialCase: [String: Set<String>] = [:]
        for item in known { officialCase[item.key, default: []].insert(item.spelling) }
        for entry in entries {
            let canonical = entry.canonical
            let characters = Array(DictionaryDocument.key(canonical))
            guard characters.count >= 4 else { continue }
            let key = String(characters)
            if let spellings = officialCase[key] {
                if !spellings.contains(canonical), let official = spellings.sorted().first {
                    issues.append(DictionaryIssue(code: .capitalization, severity: .hint, entryIDs: [entry.id],
                                                  terms: [canonical, official], suggestion: official))
                }
                continue
            }
            // Short words are within two edits of too many unrelated terms.
            guard characters.count >= 6 else { continue }
            var nearest: (spelling: String, distance: Int)?
            for item in known {
                guard abs(item.characters.count - characters.count) <= 2,
                      let distance = boundedDistance(characters, item.characters, limit: 2) else { continue }
                if nearest == nil || distance < nearest!.distance { nearest = (item.spelling, distance) }
            }
            if let nearest {
                issues.append(DictionaryIssue(code: .unusualSpelling, severity: .warning, entryIDs: [entry.id],
                                              terms: [canonical, nearest.spelling], suggestion: nearest.spelling))
            }
        }

        // Canonical spellings against each other.
        for i in entries.indices {
            for j in entries.indices where j > i {
                let a = Array(DictionaryDocument.key(entries[i].canonical)), b = Array(DictionaryDocument.key(entries[j].canonical))
                guard a.count >= 5, b.count >= 5, abs(a.count - b.count) <= 2,
                      let distance = boundedDistance(a, b, limit: 2), distance > 0 else { continue }
                let suggestion = [entries[i].canonical, entries[j].canonical]
                    .first { officialCase[DictionaryDocument.key($0)]?.contains($0) == true }
                issues.append(DictionaryIssue(code: .nearDuplicateCanonical, severity: .warning,
                                              entryIDs: [entries[i].id, entries[j].id],
                                              terms: [entries[i].canonical, entries[j].canonical], suggestion: suggestion))
            }
        }

        // A phrase that contains another entry's variant is corrected only partially:
        // «Анти Айдол» (anti-idle) over «Айдол»/«Айдл» (idle) turns «анти айдл» into «анти idle».
        var singleOwner: [String: (entry: DictionaryEntry, term: String)] = [:]
        var singleTerms: [String: [String]] = [:]
        for item in active where !item.exact.contains(" ") {
            singleOwner[item.exact] = (item.entry, item.term)
            singleTerms[item.entry.id, default: []].append(item.term)
        }
        for item in active {
            let words = item.term.split(whereSeparator: \.isWhitespace).map(String.init)
            guard words.count >= 2 else { continue }
            for position in [words.startIndex, words.index(before: words.endIndex)] {
                let word = words[position]
                guard let owner = singleOwner[DictionaryDocument.key(word)], owner.entry.id != item.entry.id else { continue }
                for alternative in singleTerms[owner.entry.id] ?? [] {
                    guard DictionaryDocument.key(alternative) != DictionaryDocument.key(word),
                          hasCyrillic(alternative) == hasCyrillic(word) else { continue }
                    var candidate = words
                    candidate[position] = alternative
                    let phrase = candidate.joined(separator: " ")
                    let phraseKey = DictionaryDocument.key(phrase)
                    guard !active.contains(where: { $0.entry.id == item.entry.id && $0.exact == phraseKey }) else { continue }
                    issues.append(DictionaryIssue(code: .phraseOverlap, severity: .hint,
                                                  entryIDs: [item.entry.id, owner.entry.id],
                                                  terms: [item.term, word, owner.entry.canonical], suggestion: phrase))
                }
            }
        }

        return issues.sorted {
            if $0.code.rawValue != $1.code.rawValue { return $0.code.rawValue < $1.code.rawValue }
            if $0.entryIDs != $1.entryIDs { return $0.entryIDs.lexicographicallyPrecedes($1.entryIDs) }
            return $0.terms.lexicographicallyPrecedes($1.terms)
        }
    }

    private static func hasCyrillic(_ value: String) -> Bool {
        value.unicodeScalars.contains { (0x0400...0x052F).contains($0.value) }
    }

    /// Damerau–Levenshtein distance, or nil when it exceeds `limit`.
    static func boundedDistance(_ a: [Character], _ b: [Character], limit: Int) -> Int? {
        guard abs(a.count - b.count) <= limit else { return nil }
        if a.isEmpty { return b.count <= limit ? b.count : nil }
        var previous2 = Array(0...b.count)
        var previous = Array(0...b.count)
        for (i, left) in a.enumerated() {
            var current = [Int](repeating: limit + 1, count: b.count + 1)
            current[0] = i + 1
            var rowMinimum = current[0]
            for (j, right) in b.enumerated() {
                let cost = left == right ? 0 : 1
                var value = min(previous[j] + cost, previous[j + 1] + 1, current[j] + 1)
                if i > 0 && j > 0 && left == b[j - 1] && a[i - 1] == right { value = min(value, previous2[j - 1] + 1) }
                current[j + 1] = value
                rowMinimum = min(rowMinimum, value)
            }
            if rowMinimum > limit { return nil }
            (previous2, previous) = (previous, current)
        }
        return previous[b.count] <= limit ? previous[b.count] : nil
    }
}
