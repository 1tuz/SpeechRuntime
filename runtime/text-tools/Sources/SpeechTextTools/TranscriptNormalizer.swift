import Foundation

public struct TextEdit: Codable, Equatable, Sendable {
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

/// Exact, deterministic replacement of dictionary terms. A candidate phrase is
/// looked up in this order, and only a whole token sequence is ever replaced:
/// 1. exact key (`DictionaryDocument.key`: case and whitespace runs ignored);
/// 2. the same words with different separators: spaces and hyphens are
///    interchangeable, so «демон-сет», «демон сет» and «демонсет» are one variant;
/// 3. for a single word that already mixes Latin and Cyrillic letters only, the
///    same with the Cyrillic letters transliterated, so «Aйдл» equals «Айдл»;
/// 4. the phrase with one conservative Russian case ending stripped from every
///    Cyrillic word (plus a trailing soft sign dropped on both sides), so
///    «хельмом» matches «хельм» and «кубом контролем» matches «куб контрол».
///    One ending per word, Cyrillic words of at least four letters only, and at
///    least three letters must remain. Steps 2-4 replace nothing when two
///    entries claim the same form.
public enum TranscriptNormalizer {
    private struct Token { let value: String; let start: Int; let end: Int }
    private struct Rule { let canonical: String; let entryID: String; let reviewOnly: Bool }
    private struct FuzzyTarget { let canonical: String; let entryID: String }
    private struct RepairCandidate { let range: Range<Int>; let replacement: String; let reason: String }

    // Keep common technical spellings (C++, C#, .NET, CI/CD) in one token.
    // Otherwise an alias such as "C" could be replaced inside "C++".
    private static let tokenPattern = #"(?:\.[\p{L}\p{M}\p{N}_]+|[\p{L}\p{M}\p{N}_]+)(?:(?:[-./'’][\p{L}\p{M}\p{N}_]+)|[+#]+)*"#
    private static let tokenRegex: NSRegularExpression = {
        // The literal pattern is exercised by every tokenizer test.
        try! NSRegularExpression(pattern: tokenPattern)
    }()

    private struct RuleIndex {
        var exact: [String: Rule] = [:]
        var fuzzy: [String: FuzzyTarget] = [:]
        var bySeparators: [String: [Rule]] = [:]
        var byScript: [String: [Rule]] = [:]
        var byStem: [String: [Rule]] = [:]

        init(_ entries: [DictionaryEntry]) throws {
            for entry in entries {
                for source in [entry.canonical] + entry.aliases {
                    let key = DictionaryDocument.key(source)
                    let rule = Rule(canonical: entry.canonical, entryID: entry.id, reviewOnly: entry.reviewOnly == true)
                    if let existing = exact[key], existing.entryID != entry.id {
                        throw DictionaryError.invalid("conflicting terms across dictionary entries")
                    }
                    exact[key] = rule
                    if entry.suggestSimilar && !key.contains(" ") { fuzzy[key] = FuzzyTarget(canonical: entry.canonical, entryID: entry.id) }
                    bySeparators[TranscriptNormalizer.relaxedKey(source), default: []].append(rule)
                    byScript[TranscriptNormalizer.scriptKey(source), default: []].append(rule)
                    byStem[TranscriptNormalizer.stemKey(source), default: []].append(rule)
                }
            }
        }

        /// `singleToken` marks a phrase that is one word. Only such a word may
        /// have both scripts inside it; a Russian word next to an English one is
        /// ordinary speech and is never transliterated.
        func rule(for phrase: String, singleToken: Bool) -> Rule? {
            if let rule = exact[DictionaryDocument.key(phrase)] { return rule }
            if let rule = TranscriptNormalizer.unambiguous(bySeparators[TranscriptNormalizer.relaxedKey(phrase)]) { return rule }
            if singleToken, TranscriptNormalizer.mixesScripts(phrase) {
                return TranscriptNormalizer.unambiguous(byScript[TranscriptNormalizer.scriptKey(phrase)])
            }
            return nil
        }

        /// Last-resort lookup for Russian case forms. Runs only when the exact,
        /// separator and transliteration lookups all missed.
        func stemRule(for phrase: String) -> Rule? {
            TranscriptNormalizer.unambiguous(byStem[TranscriptNormalizer.stemKey(phrase)])
        }
    }

    /// Keep the compiled lookup tables for repeated finals in one process.
    /// Compare the full document: external edits may leave `revision` unchanged.
    private final class RuleIndexCache: @unchecked Sendable {
        private let lock = NSLock()
        private var document: DictionaryDocument?
        private var index: RuleIndex?

        func index(for current: DictionaryDocument) throws -> RuleIndex {
            lock.lock(); defer { lock.unlock() }
            if document == current, let index { return index }
            let built = try RuleIndex(current.entries.filter(\.enabled))
            document = current
            index = built
            return built
        }
    }

    private static let ruleIndexCache = RuleIndexCache()

    /// Several enabled entries claiming one relaxed form make it ambiguous.
    private static func unambiguous(_ bucket: [Rule]?) -> Rule? {
        guard let bucket, bucket.allSatisfy({ $0.entryID == bucket[0].entryID }) else { return nil }
        return bucket.first
    }

    /// Case-insensitive key that also ignores spaces, hyphens and the ё/е
    /// distinction inside a term.
    static func relaxedKey(_ value: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in DictionaryDocument.key(value).unicodeScalars where scalar != " " && scalar != "-" {
            result.append(scalar == "ё" ? "е" : scalar)
        }
        return String(result)
    }

    private static let transliteration: [Unicode.Scalar: String] = [
        "а": "a", "б": "b", "в": "v", "г": "g", "д": "d", "е": "e", "ё": "e", "ж": "zh", "з": "z",
        "и": "i", "й": "j", "к": "k", "л": "l", "м": "m", "н": "n", "о": "o", "п": "p", "р": "r",
        "с": "s", "т": "t", "у": "u", "ф": "f", "х": "h", "ц": "c", "ч": "ch", "ш": "sh", "щ": "sch",
        "ъ": "", "ы": "y", "ь": "", "э": "e", "ю": "yu", "я": "ya",
    ]

    /// `relaxedKey` with Cyrillic letters rewritten in Latin. Compared only for
    /// words that already mix both scripts, so an ordinary Russian word never
    /// equals a Latin term.
    static func scriptKey(_ value: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in relaxedKey(value).unicodeScalars {
            if let latin = transliteration[scalar] { result.append(contentsOf: latin.unicodeScalars) }
            else { result.append(scalar) }
        }
        return String(result)
    }

    /// Russian case endings, longest first. Only one is ever stripped, only
    /// whole endings match, and a short stem is never produced: the constraints
    /// below keep function words («нет», «как», «или») and two-letter stems out.
    private static let caseEndings = [
        "ами", "ями", "ого", "его", "ому", "ему", "ыми", "ими",
        "ья", "ье", "ью", "ой", "ей", "ом", "ем", "ам", "ям", "ах", "ях",
        "ую", "ые", "ие", "ый", "ий", "ая", "яя", "ое", "ее", "ых", "их",
        "а", "я", "ы", "и", "у", "ю", "е", "о", "ь",
    ]

    private static func isCyrillicWord(_ word: String) -> Bool {
        !word.isEmpty && word.unicodeScalars.allSatisfy { scalar in
            (0x0410...0x044F).contains(scalar.value) || (0x0450...0x045F).contains(scalar.value)
                || (0x0400...0x040F).contains(scalar.value) || (0x0460...0x052F).contains(scalar.value)
        }
    }

    /// One conservative ending strip per Cyrillic word. Words shorter than four
    /// letters, mixed-script words and anything leaving fewer than three letters
    /// stay untouched, so ordinary short Russian words are never reshaped. A
    /// trailing soft sign is dropped afterwards on both sides, so oblique forms
    /// of soft-sign nouns stem to the same key as their base form
    /// («модели» -> «модель» -> «модел», «модель» -> «модел»).
    private static func stemmedWord(_ word: String) -> String {
        let folded = word.replacingOccurrences(of: "ё", with: "е")
        guard isCyrillicWord(folded), folded.count >= 4 else { return folded }
        var stem = folded
        for ending in caseEndings where stem.hasSuffix(ending) && stem.count - ending.count >= 3 {
            stem = String(stem.dropLast(ending.count))
            break
        }
        if stem.count >= 4, stem.hasSuffix("ь") { stem = String(stem.dropLast(1)) }
        return stem
    }

    /// `relaxedKey` semantics (case, ё/е, spaces and hyphens ignored) plus the
    /// ending strip above per word. Both dictionary terms and candidate phrases
    /// go through the same function, so a match always compares like with like;
    /// a Cyrillic key never equals a Latin one because nothing transliterates.
    static func stemKey(_ value: String) -> String {
        DictionaryDocument.key(value)
            .split(whereSeparator: { $0.isWhitespace || $0 == "-" })
            .map { stemmedWord(String($0)) }
            .joined()
    }

    private static func mixesScripts(_ value: String) -> Bool {
        var cyrillic = false, latin = false
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x0410...0x044F, 0x0450...0x045F, 0x0400...0x040F, 0x0460...0x052F: cyrillic = true
            case 0x0041...0x005A, 0x0061...0x007A: latin = true
            default: break
            }
        }
        return cyrillic && latin
    }

    /// Whether the tokenizer can ever match `term` as one whole phrase: every
    /// character must belong to a token, and only plain horizontal whitespace
    /// may separate the tokens.
    public static func isMatchableTerm(_ term: String) -> Bool {
        let ns = term as NSString
        let tokens = tokenRegex.matches(in: term, range: NSRange(location: 0, length: ns.length))
        guard let first = tokens.first, let last = tokens.last,
              first.range.location == 0, NSMaxRange(last.range) == ns.length else { return false }
        for (previous, next) in zip(tokens, tokens.dropFirst()) {
            let between = ns.substring(with: NSRange(location: NSMaxRange(previous.range), length: next.range.location - NSMaxRange(previous.range)))
            if between.contains(where: { !$0.isWhitespace || $0.isNewline }) { return false }
        }
        return true
    }

    public static func normalize(_ text: String, document: DictionaryDocument, cleanup: Bool = true,
                                 suggestSimilar: Bool = false, suggestRepairs: Bool = false,
                                 maxCharacters: Int = 100_000, maxTokens: Int = 20_000) throws -> NormalizationResult {
        try document.validate()
        guard text.count <= maxCharacters else { throw DictionaryError.invalid("transcript exceeds \(maxCharacters) characters") }
        let ns = text as NSString
        let allTokens = tokenRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { m in
            Token(value: ns.substring(with: m.range), start: m.range.location, end: NSMaxRange(m.range))
        }
        guard allTokens.count <= maxTokens else { throw DictionaryError.invalid("transcript has too many tokens") }
        let protected = try protectedRanges(text, length: ns.length)
        let protectedTokens = allTokens.map { intersects($0.start..<$0.end, protected) }
        let ruleIndex = try ruleIndexCache.index(for: document)

        var suggestions: [TextSuggestion] = []
        var reviewCount = 0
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
                    // The stem lookup participates like the other tiers, so the
                    // longest phrase still wins; it only fills the gaps where
                    // exact, separator and transliteration keys all missed.
                    if let rule = ruleIndex.rule(for: phrase, singleToken: j == i) { best = (j, rule, phrase) }
                    else if let rule = ruleIndex.stemRule(for: phrase) { best = (j, rule, phrase) }
                }
                if let (j, rule, phrase) = best {
                    let start = allTokens[i].start, end = allTokens[j].end
                    if phrase != rule.canonical && rule.reviewOnly {
                        reviewCount += 1
                        if suggestions.count < 64 {
                            suggestions.append(TextSuggestion(start: start, length: end-start, observed: phrase,
                                replacement: rule.canonical, reason: "dictionary confirmation", entryID: rule.entryID))
                        }
                    } else if phrase != rule.canonical {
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


        var warnings: [String] = []
        if reviewCount > 0 { warnings.append("Dictionary replacements awaiting confirmation: \(reviewCount)") }
        let fuzzyAllowed = text.count <= 20_000 && allTokens.count <= 1_000
        if suggestSimilar && !fuzzyAllowed { warnings.append("Similarity suggestions skipped: transcript exceeds the 20,000-character or 1,000-token analysis limit.") }
        if suggestSimilar && fuzzyAllowed {
            for (index, token) in allTokens.enumerated() where !protectedTokens[index] && !consumed.contains(index) {
                let word = DictionaryDocument.key(token.value)
                guard word.count >= 7, ruleIndex.exact[word] == nil else { continue }
                let candidates = ruleIndex.fuzzy.filter { $0.key.count >= 7 && abs($0.key.count - word.count) <= 1 && distanceOne(word, $0.key) }
                let targets = Dictionary(grouping: candidates.values, by: \.entryID)
                if targets.count == 1, let match = targets.values.first?.first, suggestions.count < 64 {
                    suggestions.append(TextSuggestion(start: token.start, length: token.end-token.start, observed: token.value, replacement: match.canonical, reason: "similar dictionary term; review before applying", entryID: match.entryID))
                }
            }
            if suggestions.count == 64 { warnings.append("Similarity proposals capped at 64.") }
        }
        if suggestRepairs && suggestions.count < 64 {
            let repairAnalysisAllowed = text.count <= 20_000 && allTokens.count <= 1_000
            if repairAnalysisAllowed {
                let previousCount = suggestions.count
                suggestions.append(contentsOf: try repairSuggestions(text, tokens: allTokens, protected: protected, limit: 64 - previousCount))
                if previousCount < 64 && suggestions.count == 64 {
                    warnings.append("Repair proposals capped at 64.")
                }
            } else {
                warnings.append("Repair suggestions skipped: transcript exceeds the 20,000-character or 1,000-token analysis limit.")
            }
        }
        var output = text
        let mutable = NSMutableString(string: output)
        for edit in edits.sorted(by: { $0.start > $1.start }) { mutable.replaceCharacters(in: NSRange(location: edit.start, length: edit.length), with: edit.to) }
        output = mutable as String
        return NormalizationResult(rawText: text, text: output, dictionaryRevision: document.revision, edits: edits.sorted { $0.start < $1.start }, suggestions: suggestions.sorted { $0.start < $1.start }, warnings: warnings)
    }

    private static func repairSuggestions(_ text: String, tokens: [Token], protected: [Range<Int>], limit: Int) throws -> [TextSuggestion] {
        guard limit > 0 else { return [] }
        let ns = text as NSString
        let numberWord = #"(?:ноль|нуль|один|одна|одно|два|две|три|четыре|четырёх|четырех|пять|шесть|семь|восемь|девять|десять|одиннадцать|двенадцать|тринадцать|четырнадцать|пятнадцать|шестнадцать|семнадцать|восемнадцать|девятнадцать|двадцать)"#
        let number = #"(?:\d{1,9}|"# + numberWord + #")"#
        let marker = #"(?<![\p{L}\p{M}\p{N}_])(?:хотя[\t ]+нет|нет[\t ]*,[\t ]*лучше|я[\t ]+имел[\t ]+в[\t ]+виду|нет[\t ]*[,—–-]|ой|точнее|вернее)(?![\p{L}\p{M}\p{N}_])"#
        let betweenMarker = #"[\t ]*,?[\t ]*"# + marker + #"[\t ]*,?[\t ]*"#
        let numberBoundaryLeft = #"(?<![\p{L}\p{M}\p{N}_.,:/+−-])"#
        let numberBoundaryRight = #"(?![\p{L}\p{M}\p{N}_:/+−-]|[.,]\d)"#
        var candidates: [RepairCandidate] = []

        func addMatches(_ pattern: String, _ makeCandidate: (NSTextCheckingResult) -> RepairCandidate?) throws {
            let regex = try NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                if let candidate = makeCandidate(match) { candidates.append(candidate) }
            }
        }

        // Explicit environment-choice corrections use a small allow-list, not arbitrary noun replacement.
        let environments = #"(?:staging|production|stage|prod|development|dev|testing|test|preprod)"#
        try addMatches(
            #"(?<![\p{L}\p{M}\p{N}_])"# + #"(в[\t ]+)"# + "(" + environments + ")" + betweenMarker + #"(в[\t ]+)"# + "(" + environments + #")(?![\p{L}\p{M}\p{N}_])"#
        ) { match in
            guard match.range(at: 3).location != NSNotFound, match.range(at: 4).location != NSNotFound else { return nil }
            let range = match.range
            let replacement = ns.substring(with: match.range(at: 3)) + ns.substring(with: match.range(at: 4))
            return RepairCandidate(range: range.location..<NSMaxRange(range), replacement: replacement, reason: "possible explicit environment correction; review before applying")
        }

        let portPattern = numberBoundaryLeft + #"(порт[\t ]*)(\d{1,5})"# + betweenMarker + #"(\d{1,5})"# + numberBoundaryRight
        try addMatches(portPattern) { match in
            guard match.range(at: 1).location != NSNotFound, match.range(at: 2).location != NSNotFound,
                  match.range(at: 3).location != NSNotFound,
                  let oldPort = Int(ns.substring(with: match.range(at: 2))), let newPort = Int(ns.substring(with: match.range(at: 3))),
                  (1...65_535).contains(oldPort), (1...65_535).contains(newPort) else { return nil }
            let range = match.range
            let replacement = ns.substring(with: match.range(at: 1)) + ns.substring(with: match.range(at: 3))
            return RepairCandidate(range: range.location..<NSMaxRange(range), replacement: replacement, reason: "possible port correction; review before applying")
        }

        let unit = #"(?:секунд(?:а|ы|у|е|ой)?|минут(?:а|ы|у|е|ой)?|час(?:а|ы|ов|у|е|ом)?|реплик(?:а|и|у|е|ой)?)"#
        let unitPattern = numberBoundaryLeft + "(" + number + ")[\\t ]+(" + unit + ")[\\t ]*,?[\\t ]*" + marker + "[\\t ]*,?[\\t ]*(" + number + ")[\\t ]+(" + unit + ")" + numberBoundaryRight
        try addMatches(unitPattern) { match in
            guard (1...4).allSatisfy({ match.range(at: $0).location != NSNotFound }) else { return nil }
            let firstUnit = ns.substring(with: match.range(at: 2))
            let second = ns.substring(with: match.range(at: 3)), secondUnit = ns.substring(with: match.range(at: 4))
            guard unitFamily(firstUnit) == unitFamily(secondUnit) else { return nil }
            let range = match.range
            return RepairCandidate(range: range.location..<NSMaxRange(range), replacement: second + " " + secondUnit, reason: "possible numeric correction with a matching unit; review before applying")
        }

        let numberPattern = numberBoundaryLeft + "(" + number + ")[\\t ]*,?[\\t ]*" + marker + "[\\t ]*,?[\\t ]*(" + number + ")" + numberBoundaryRight
        try addMatches(numberPattern) { match in
            guard match.range(at: 1).location != NSNotFound, match.range(at: 2).location != NSNotFound else { return nil }
            let second = ns.substring(with: match.range(at: 2))
            guard !hasPortPrefix(before: match.range.location, tokens: tokens, in: ns) else { return nil }
            let range = match.range
            return RepairCandidate(range: range.location..<NSMaxRange(range), replacement: second, reason: "possible numeric self-correction; review before applying")
        }

        // A preceding "не" is negation. A following marker plus operand makes a chain ambiguous.
        candidates = candidates.filter { candidate in
            guard !intersects(candidate.range, protected) else { return false }
            guard let previous = previousToken(before: candidate.range.lowerBound, in: tokens), DictionaryDocument.key(previous.value) == "не" else { return true }
            return false
        }
        candidates.sort { $0.range.lowerBound < $1.range.lowerBound }

        let nextOperand = #"(?:"# + number + #"|в[\t ]+"# + environments + ")"
        let followupRegex = try NSRegularExpression(pattern: betweenMarker + nextOperand, options: [.caseInsensitive])
        let followups = followupRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var followupIndex = 0
        candidates = candidates.filter { candidate in
            while followupIndex < followups.count && followups[followupIndex].range.location < candidate.range.upperBound { followupIndex += 1 }
            guard followupIndex < followups.count else { return true }
            let gap = ns.substring(with: NSRange(location: candidate.range.upperBound, length: followups[followupIndex].range.location - candidate.range.upperBound))
            return !gap.allSatisfy { $0 == "," || ($0.isWhitespace && !$0.isNewline) }
        }

        var ambiguous = Set<Int>()
        var group: [Int] = []
        var groupEnd = -1
        for index in candidates.indices {
            if candidates[index].range.lowerBound < groupEnd {
                group.append(index)
                groupEnd = max(groupEnd, candidates[index].range.upperBound)
            } else {
                if group.count > 1 { ambiguous.formUnion(group) }
                group = [index]
                groupEnd = candidates[index].range.upperBound
            }
        }
        if group.count > 1 { ambiguous.formUnion(group) }
        return candidates.enumerated().compactMap { index, candidate in
            guard !ambiguous.contains(index) else { return nil }
            let observed = ns.substring(with: NSRange(location: candidate.range.lowerBound, length: candidate.range.count))
            return TextSuggestion(start: candidate.range.lowerBound, length: candidate.range.count, observed: observed, replacement: candidate.replacement, reason: candidate.reason)
        }.prefix(limit).map { $0 }
    }

    private static func previousToken(before location: Int, in tokens: [Token]) -> Token? {
        var lower = 0, upper = tokens.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if tokens[middle].end <= location { lower = middle + 1 }
            else { upper = middle }
        }
        return lower > 0 ? tokens[lower - 1] : nil
    }

    private static func unitFamily(_ value: String) -> String? {
        switch DictionaryDocument.key(value) {
        case "секунда", "секунды", "секунд", "секунду", "секунде", "секундой": return "time.seconds"
        case "минута", "минуты", "минут", "минуту", "минуте", "минутой": return "time.minutes"
        case "час", "часа", "часов", "часу", "часе", "часом": return "time.hours"
        case "реплика", "реплики", "реплик", "реплику", "реплике", "репликой": return "count.replicas"
        default: return nil
        }
    }

    private static func hasPortPrefix(before location: Int, tokens: [Token], in text: NSString) -> Bool {
        guard let previous = previousToken(before: location, in: tokens), DictionaryDocument.key(previous.value) == "порт" else { return false }
        let gap = text.substring(with: NSRange(location: previous.end, length: location - previous.end))
        return gap.allSatisfy(\.isWhitespace)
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
