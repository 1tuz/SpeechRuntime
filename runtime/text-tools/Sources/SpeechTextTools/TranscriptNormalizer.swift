import Foundation

public struct TextEdit: Codable, Sendable {
    public let start: Int
    public let length: Int
    public let from: String
    public let to: String
    public let reason: String
    public init(start: Int, length: Int, from: String, to: String, reason: String) {
        self.start = start; self.length = length; self.from = from; self.to = to; self.reason = reason
    }
}

public struct TextSuggestion: Codable, Sendable {
    public let start: Int
    public let length: Int
    public let observed: String
    public let replacement: String
    public let reason: String
    public let entryID: String?
    public init(start: Int, length: Int, observed: String, replacement: String, reason: String, entryID: String? = nil) {
        self.start = start; self.length = length; self.observed = observed; self.replacement = replacement; self.reason = reason
        self.entryID = entryID
    }
}

public struct NormalizationResult: Codable, Sendable {
    public let rawText: String
    public let text: String
    public let dictionaryRevision: Int
    public let edits: [TextEdit]
    public let suggestions: [TextSuggestion]
    public let warnings: [String]
    public init(rawText: String, text: String, dictionaryRevision: Int, edits: [TextEdit], suggestions: [TextSuggestion], warnings: [String]) {
        self.rawText = rawText; self.text = text; self.dictionaryRevision = dictionaryRevision
        self.edits = edits; self.suggestions = suggestions; self.warnings = warnings
    }
}

public enum TranscriptNormalizer {
    private struct Token { let value: String; let start: Int; let end: Int }
    private struct Rule { let canonical: String; let entryID: String }
    private struct FuzzyTarget { let canonical: String; let entryID: String }

    public static func normalize(_ text: String, document: DictionaryDocument, profiles: [String], cleanup: Bool = true, suggestSimilar: Bool = false, suggestRepairs: Bool = false) throws -> NormalizationResult {
        try document.validate()
        guard text.count <= 100_000 else { throw DictionaryError.invalid("transcript exceeds 100,000 characters") }
        let selected = document.entries.filter { $0.enabled && profiles.contains($0.profile) }
        // Keep common technical spellings (C++, C#, .NET, CI/CD) in one token.
        // Otherwise an alias such as "C" could be replaced inside "C++".
        let tokenPattern = try NSRegularExpression(pattern: #"(?:\.[\p{L}\p{M}\p{N}_]+|[\p{L}\p{M}\p{N}_]+)(?:(?:[-./'’][\p{L}\p{M}\p{N}_]+)|[+#]+)*"#)
        let ns = text as NSString
        let allTokens = tokenPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { m in
            Token(value: ns.substring(with: m.range), start: m.range.location, end: NSMaxRange(m.range))
        }
        guard allTokens.count <= 20_000 else { throw DictionaryError.invalid("transcript has too many tokens") }
        let protected = try protectedRanges(text, length: ns.length)
        let protectedTokens = allTokens.map { intersects($0.start..<$0.end, protected) }
        var rules: [String: Rule] = [:]
        var fuzzy: [String: FuzzyTarget] = [:]
        for entry in selected {
            for source in [entry.canonical] + entry.aliases {
                let key = DictionaryDocument.key(source)
                if let existing = rules[key], existing.entryID != entry.id {
                    throw DictionaryError.invalid("conflicting terms in selected profiles")
                }
                rules[key] = Rule(canonical: entry.canonical, entryID: entry.id)
                if entry.suggestSimilar && !key.contains(" ") { fuzzy[key] = FuzzyTarget(canonical: entry.canonical, entryID: entry.id) }
            }
        }

        var edits: [TextEdit] = []
        var consumed = Set<Int>()
        do {
            var i = 0
            while i < allTokens.count {
                if protectedTokens[i] { i += 1; continue }
                var best: (Int, Rule, String)?
                for j in i..<min(allTokens.count, i + 7) {
                    if protectedTokens[j] { break }
                    if j > i {
                        let between = ns.substring(with: NSRange(location: allTokens[j-1].end, length: allTokens[j].start - allTokens[j-1].end))
                        if between.isEmpty || between.contains(where: { !$0.isWhitespace || $0.isNewline }) { break }
                    }
                    let phrase = ns.substring(with: NSRange(location: allTokens[i].start, length: allTokens[j].end - allTokens[i].start))
                    if let rule = rules[DictionaryDocument.key(phrase)] { best = (j, rule, phrase) }
                }
                if let (j, rule, phrase) = best {
                    let start = allTokens[i].start, end = allTokens[j].end
                    if phrase != rule.canonical {
                        edits.append(TextEdit(start: start, length: end-start, from: phrase, to: rule.canonical, reason: "dictionary alias"))
                    }
                    consumed.formUnion(i...j); i = j + 1
                } else { i += 1 }
            }
        }

        if cleanup {
            let whitespace = try NSRegularExpression(pattern: #"[\t ]{2,}"#)
            // Alias edits are already ordered and disjoint. Whitespace matches are disjoint
            // too; scanning all previously appended whitespace edits would be quadratic.
            let aliasRanges = edits.map { $0.start..<($0.start + $0.length) }
            for match in whitespace.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let r = match.range
                if intersects(r.location..<NSMaxRange(r), protected) || intersects(r.location..<NSMaxRange(r), aliasRanges) { continue }
                edits.append(TextEdit(start: r.location, length: r.length, from: ns.substring(with: r), to: " ", reason: "horizontal whitespace cleanup"))
            }
        }

        var suggestions: [TextSuggestion] = []
        var warnings: [String] = []
        let fuzzyAllowed = text.count <= 20_000 && allTokens.count <= 1_000
        if suggestSimilar && !fuzzyAllowed { warnings.append("Similarity suggestions skipped: transcript exceeds the 20,000-character or 1,000-token analysis limit.") }
        if suggestSimilar && fuzzyAllowed {
            for (index, token) in allTokens.enumerated() where !protectedTokens[index] && !consumed.contains(index) {
                let word = DictionaryDocument.key(token.value)
                guard word.count >= 7, rules[word] == nil else { continue }
                let candidates = fuzzy.filter { $0.key.count >= 7 && abs($0.key.count - word.count) <= 1 && distanceOne(word, $0.key) }
                let targets = Dictionary(grouping: candidates.values, by: \.entryID)
                if targets.count == 1, let match = targets.values.first?.first, suggestions.count < 64 {
                    suggestions.append(TextSuggestion(start: token.start, length: token.end-token.start, observed: token.value, replacement: match.canonical, reason: "similar dictionary term; review before applying", entryID: match.entryID))
                }
            }
            if suggestions.count == 64 { warnings.append("Similarity proposals capped at 64.") }
        }
        if suggestRepairs {
            let repair = try NSRegularExpression(pattern: #"(?iu)(?<![\p{L}\p{M}\p{N}_.,:/+−-])(ноль|нуль|один|одна|одно|два|две|три|четыре|пять|шесть|семь|восемь|девять|\d+)[\t ]*,?[\t ]*\b(?:ой|точнее)\b[\t ]*,?[\t ]*\b(ноль|нуль|один|одна|одно|два|две|три|четыре|пять|шесть|семь|восемь|девять|\d+)(?![\p{L}\p{M}\p{N}_:/+−-]|[.,]\d)"#)
            let tokenIndexByStart = Dictionary(uniqueKeysWithValues: allTokens.enumerated().map { ($0.element.start, $0.offset) })
            for m in repair.matches(in: text, range: NSRange(location: 0, length: ns.length)) where !intersects(m.range.location..<NSMaxRange(m.range), protected) {
                if suggestions.count >= 64 { break }
                guard let tokenIndex = tokenIndexByStart[m.range.location] else { continue }
                if tokenIndex > 0 {
                    let previous = allTokens[tokenIndex - 1]
                    let gap = ns.substring(with: NSRange(location: previous.end, length: m.range.location - previous.end))
                    if DictionaryDocument.key(previous.value) == "не",
                       !gap.isEmpty, gap.allSatisfy({ $0.isWhitespace && !$0.isNewline }) { continue }
                }
                let observed = ns.substring(with: m.range)
                let replacement = ns.substring(with: m.range(at: 2))
                if suggestions.count < 64 { suggestions.append(TextSuggestion(start: m.range.location, length: m.range.length, observed: observed, replacement: replacement, reason: "possible spoken numeric self-correction; review before applying")) }
            }
            if suggestions.count == 64 && !warnings.contains("Repair proposals capped at 64.") { warnings.append("Repair proposals capped at 64.") }
        }
        var output = text
        let mutable = NSMutableString(string: output)
        for edit in edits.sorted(by: { $0.start > $1.start }) { mutable.replaceCharacters(in: NSRange(location: edit.start, length: edit.length), with: edit.to) }
        output = mutable as String
        return NormalizationResult(rawText: text, text: output, dictionaryRevision: document.revision, edits: edits.sorted { $0.start < $1.start }, suggestions: suggestions.sorted { $0.start < $1.start }, warnings: warnings)
    }

    private static func protectedRanges(_ text: String, length: Int) throws -> [Range<Int>] {
        let regexes = [#"(?i)\b(?:https?://|www\.)[^\s]+"#, #"[\p{L}0-9._%+-]+@[\p{L}0-9.-]+\.[A-Za-z]{2,}"#, #"`[^`\n]*`"#, #"(?s)```.*?```"#, #"(?m)^[\t ]*(?:\$|#)[\t ]+[^\n]+"#]
        let ranges = try regexes.flatMap { pattern -> [Range<Int>] in
            let re = try NSRegularExpression(pattern: pattern)
            return re.matches(in: text, range: NSRange(location: 0, length: length)).map { $0.range.location..<NSMaxRange($0.range) }
        }.sorted { $0.lowerBound < $1.lowerBound }
        var merged: [Range<Int>] = []
        for range in ranges {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else { merged.append(range) }
        }
        return merged
    }
    /// Requires ordered, disjoint ranges. All callers construct that representation.
    private static func intersects(_ range: Range<Int>, _ protected: [Range<Int>]) -> Bool {
        var lower = 0, upper = protected.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if protected[middle].upperBound <= range.lowerBound { lower = middle + 1 }
            else { upper = middle }
        }
        return lower < protected.count && protected[lower].lowerBound < range.upperBound
    }
    private static func distanceOne(_ a: String, _ b: String) -> Bool {
        let x = Array(a), y = Array(b)
        guard abs(x.count-y.count) <= 1 else { return false }
        var i = 0, j = 0, edits = 0
        while i < x.count && j < y.count {
            if x[i] == y[j] { i += 1; j += 1; continue }
            edits += 1; if edits > 1 { return false }
            if x.count == y.count { i += 1; j += 1 } else if x.count > y.count { i += 1 } else { j += 1 }
        }
        if i < x.count || j < y.count { edits += 1 }
        return edits == 1
    }
}
