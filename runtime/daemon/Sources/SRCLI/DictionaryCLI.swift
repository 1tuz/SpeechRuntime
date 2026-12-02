import CryptoKit
import Foundation
import SpeechTextTools

enum DictionaryCLI {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private struct Options {
        var scalar: [String: String] = [:]
        var repeated: [String: [String]] = [:]
        var flags: Set<String> = []
    }

    private struct ListJSON: Encodable {
        let version: Int
        let revision: Int
        let entries: [DictionaryEntry]
        let warnings: [String]
    }

    private struct NormalizeJSON: Encodable {
        let rawText: String
        let text: String
        let dictionaryRevision: Int
        let dictionaryEtag: String
        let edits: [TextEdit]
        let suggestions: [TextSuggestion]
        let warnings: [String]
    }

    static func run(_ arguments: [String]) async throws -> String {
        if arguments.contains("--help") || arguments.contains("-h") {
            return help(for: arguments)
        }

        var remaining = arguments
        var filePath: String?
        while remaining.first == "--file" {
            remaining.removeFirst()
            guard filePath == nil else { throw Failure("--file may be specified only once") }
            guard let value = remaining.first, !value.hasPrefix("--") else { throw Failure("--file requires a path") }
            filePath = value
            remaining.removeFirst()
        }
        if remaining.contains("--file") { throw Failure("--file is a group option and must appear before the dictionary subcommand") }
        if remaining.contains(where: isProfileOption) {
            throw Failure("profiles are no longer supported; the dictionary is global")
        }
        guard let command = remaining.first else { return rootHelp }
        remaining.removeFirst()

        let url = filePath.map { URL(fileURLWithPath: $0).standardizedFileURL } ?? DictionaryStore.defaultURL
        let store = DictionaryStore(url: url)
        switch command {
        case "path":
            guard remaining.isEmpty else { throw Failure("path takes no arguments") }
            return url.path
        case "list":
            return try await list(remaining, store: store)
        case "add":
            return try await add(remaining, store: store)
        case "update":
            return try await update(remaining, store: store)
        case "alias":
            return try await alias(remaining, store: store)
        case "remove":
            return try await remove(remaining, store: store)
        case "normalize":
            return try await normalize(remaining, store: store)
        case "validate":
            return try await validate(remaining, store: store)
        case "lint":
            return try await lint(remaining, store: store)
        default:
            throw Failure("unknown dictionary command \(command)\n\(rootHelp)")
        }
    }

    private static func list(_ arguments: [String], store: DictionaryStore) async throws -> String {
        let options = try parseOptions(arguments, scalar: [], repeated: [], flags: ["--json"])
        let snapshot = try await store.load()
        try rejectWarning(snapshot)
        let entries = snapshot.document.entries.sorted { $0.id < $1.id }
        let warnings = snapshot.sourceData == nil ? [missingDictionaryWarning] : []
        if options.flags.contains("--json") {
            return try encode(ListJSON(version: snapshot.document.version, revision: snapshot.document.revision,
                                       entries: entries, warnings: warnings), snakeCase: false)
        }
        guard !entries.isEmpty else { return warnings.isEmpty ? "No dictionary entries." : warnings.joined(separator: "\n") }
        return entries.map { entry in
            let aliases = entry.aliases.isEmpty ? "-" : entry.aliases.joined(separator: ", ")
            return "\(entry.id)\t\(entry.canonical)\taliases: \(aliases)\tenabled: \(entry.enabled)\tsuggest-similar: \(entry.suggestSimilar)"
        }.joined(separator: "\n")
    }

    private static func add(_ arguments: [String], store: DictionaryStore) async throws -> String {
        guard let canonical = arguments.first, !canonical.hasPrefix("--") else {
            throw Failure("usage: sr dictionary add <canonical> [--id id] [--alias a]...")
        }
        let options = try parseOptions(Array(arguments.dropFirst()), scalar: ["--id"], repeated: ["--alias"], flags: [])
        let id: String
        if let providedID = options.scalar["--id"] { id = providedID }
        else { id = try slug(canonical) }
        let aliases = options.repeated["--alias"] ?? []
        let aliasKeys = aliases.map(termKey)
        guard Set(aliasKeys).count == aliasKeys.count, !aliasKeys.contains(termKey(canonical)) else {
            throw Failure("aliases must be unique and different from the canonical spelling")
        }
        let snapshot = try await loadForEdit(store)
        var document = snapshot.document
        guard !document.entries.contains(where: { $0.id == id }) else { throw Failure("dictionary entry ID already exists: \(id)") }
        document.entries.append(DictionaryEntry(id: id, canonical: canonical, aliases: aliases))
        try document.validate()
        let saved = try await store.save(document, expected: snapshot.sourceData)
        return "added \(id) (revision \(saved.document.revision))"
    }

    private static func update(_ arguments: [String], store: DictionaryStore) async throws -> String {
        guard let id = arguments.first, !id.hasPrefix("--") else {
            throw Failure("usage: sr dictionary update <id> [--canonical s] [--enabled true|false] [--suggest-similar true|false]")
        }
        let options = try parseOptions(Array(arguments.dropFirst()), scalar: ["--canonical", "--enabled", "--suggest-similar"], repeated: [], flags: [])
        guard !options.scalar.isEmpty else { throw Failure("update requires at least one field") }
        let snapshot = try await loadForEdit(store)
        var document = snapshot.document
        guard let index = document.entries.firstIndex(where: { $0.id == id }) else { throw Failure("dictionary entry not found: \(id)") }
        if let canonical = options.scalar["--canonical"] { document.entries[index].canonical = canonical }
        if let enabled = options.scalar["--enabled"] { document.entries[index].enabled = try boolean(enabled, option: "--enabled") }
        if let suggestSimilar = options.scalar["--suggest-similar"] {
            document.entries[index].suggestSimilar = try boolean(suggestSimilar, option: "--suggest-similar")
        }
        try document.validate()
        let saved = try await store.save(document, expected: snapshot.sourceData)
        return "updated \(id) (revision \(saved.document.revision))"
    }

    private static func alias(_ arguments: [String], store: DictionaryStore) async throws -> String {
        guard arguments.count >= 3, let action = arguments.first else {
            throw Failure("usage: sr dictionary alias add|remove <id> <variant>...")
        }
        guard action == "add" || action == "remove" else { throw Failure("alias action must be add or remove") }
        let id = arguments[1]
        let variants = Array(arguments.dropFirst(2))
        guard !variants.contains(where: { $0.hasPrefix("--") }) else { throw Failure("usage: sr dictionary alias add|remove <id> <variant>...") }
        let snapshot = try await loadForEdit(store)
        var document = snapshot.document
        guard let index = document.entries.firstIndex(where: { $0.id == id }) else { throw Failure("dictionary entry not found: \(id)") }
        if action == "add" {
            for variant in variants {
                guard termKey(document.entries[index].canonical) != termKey(variant),
                      !document.entries[index].aliases.contains(where: { termKey($0) == termKey(variant) }) else {
                    throw Failure("alias already exists for \(id): \(variant)")
                }
                document.entries[index].aliases.append(variant)
            }
        } else {
            for variant in variants {
                let oldCount = document.entries[index].aliases.count
                document.entries[index].aliases.removeAll { termKey($0) == termKey(variant) }
                guard document.entries[index].aliases.count != oldCount else { throw Failure("alias not found for \(id): \(variant)") }
            }
        }
        try document.validate()
        let saved = try await store.save(document, expected: snapshot.sourceData)
        return "alias \(action) \(id) (revision \(saved.document.revision))"
    }

    private static func remove(_ arguments: [String], store: DictionaryStore) async throws -> String {
        guard arguments.count == 1, let id = arguments.first, !id.hasPrefix("--") else {
            throw Failure("usage: sr dictionary remove <id>")
        }
        let snapshot = try await loadForEdit(store)
        var document = snapshot.document
        guard let index = document.entries.firstIndex(where: { $0.id == id }) else { throw Failure("dictionary entry not found: \(id)") }
        document.entries.remove(at: index)
        let saved = try await store.save(document, expected: snapshot.sourceData)
        return "removed \(id) (revision \(saved.document.revision))"
    }

    private static func normalize(_ arguments: [String], store: DictionaryStore) async throws -> String {
        let options = try parseOptions(arguments, scalar: ["--text"], repeated: [], flags: ["--suggest-similar", "--suggest-repairs", "--no-cleanup", "--json"])
        guard let text = options.scalar["--text"] else { throw Failure("normalize requires --text <string>") }
        let snapshot = try await store.load()
        try rejectWarning(snapshot)
        var result = try TranscriptNormalizer.normalize(
            text, document: snapshot.document,
            cleanup: !options.flags.contains("--no-cleanup"),
            suggestSimilar: options.flags.contains("--suggest-similar"),
            suggestRepairs: options.flags.contains("--suggest-repairs")
        )
        var warnings = result.warnings
        if snapshot.sourceData == nil { warnings.append(missingDictionaryWarning) }
        result = NormalizationResult(rawText: result.rawText, text: result.text,
                                     dictionaryRevision: result.dictionaryRevision, edits: result.edits,
                                     suggestions: result.suggestions, warnings: warnings)
        let etag = snapshot.sourceData.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() } ?? "missing"
        if options.flags.contains("--json") {
            return try encode(NormalizeJSON(rawText: result.rawText, text: result.text,
                                            dictionaryRevision: result.dictionaryRevision, dictionaryEtag: etag,
                                            edits: result.edits, suggestions: result.suggestions, warnings: result.warnings))
        }
        var lines = [result.text]
        if !result.suggestions.isEmpty {
            lines.append("Suggestions (proposal only; UTF-16 offsets refer to raw_text):")
            lines.append(contentsOf: result.suggestions.map {
                "[\($0.start):\($0.length)] \($0.observed) -> \($0.replacement) (\($0.reason))"
            })
        }
        if !result.warnings.isEmpty { lines.append(contentsOf: result.warnings.map { "warning: \($0)" }) }
        return lines.joined(separator: "\n")
    }

    private static func validate(_ arguments: [String], store: DictionaryStore) async throws -> String {
        guard arguments.isEmpty else { throw Failure("validate takes no arguments") }
        let snapshot = try await store.load()
        try rejectWarning(snapshot)
        guard snapshot.sourceData != nil else { throw Failure("dictionary file does not exist at \(store.url.path)") }
        try snapshot.document.validate()
        // Lint findings follow the verdict: they are advice, never a validation failure.
        let lines = ["valid revision=\(snapshot.document.revision) entries=\(snapshot.document.entries.count)"]
        return (lines + lintLines(DictionaryLint.issues(in: snapshot.document))).joined(separator: "\n")
    }

    private struct LintJSON: Encodable {
        let code: DictionaryIssue.Code
        let severity: DictionaryIssue.Severity
        let entryIds: [String]
        let terms: [String]
        let suggestion: String?
        let message: String
    }

    private static func lint(_ arguments: [String], store: DictionaryStore) async throws -> String {
        let options = try parseOptions(arguments, scalar: [], repeated: [], flags: ["--json"])
        let snapshot = try await store.load()
        try rejectWarning(snapshot)
        guard snapshot.sourceData != nil else { throw Failure("dictionary file does not exist at \(store.url.path)") }
        let issues = DictionaryLint.issues(in: snapshot.document)
        if options.flags.contains("--json") {
            return try encode(issues.map {
                LintJSON(code: $0.code, severity: $0.severity, entryIds: $0.entryIDs, terms: $0.terms, suggestion: $0.suggestion, message: $0.message)
            })
        }
        return issues.isEmpty ? "no issues" : lintLines(issues).joined(separator: "\n")
    }

    private static func lintLines(_ issues: [DictionaryIssue]) -> [String] {
        issues.map { "\($0.severity.rawValue): \($0.message)" }
    }

    private static func loadForEdit(_ store: DictionaryStore) async throws -> DictionarySnapshot {
        let snapshot = try await store.load()
        try rejectWarning(snapshot)
        return snapshot
    }

    private static func rejectWarning(_ snapshot: DictionarySnapshot) throws {
        if let warning = snapshot.warning { throw Failure("refusing to use dictionary with a load warning: \(warning)") }
    }

    private static func parseOptions(_ arguments: [String], scalar: Set<String>, repeated: Set<String>, flags: Set<String>) throws -> Options {
        var result = Options()
        var index = 0
        while index < arguments.count {
            let option = arguments[index]
            if isProfileOption(option) {
                throw Failure("profiles are no longer supported; the dictionary is global")
            }
            guard option.hasPrefix("--") else { throw Failure("unexpected argument: \(option)") }
            if flags.contains(option) {
                guard result.flags.insert(option).inserted else { throw Failure("duplicate option: \(option)") }
                index += 1
                continue
            }
            guard scalar.contains(option) || repeated.contains(option) else { throw Failure("unknown option: \(option)") }
            guard index + 1 < arguments.count, !arguments[index + 1].hasPrefix("--") else {
                throw Failure("\(option) requires a value")
            }
            let value = arguments[index + 1]
            if scalar.contains(option) {
                guard result.scalar[option] == nil else { throw Failure("duplicate scalar option: \(option)") }
                result.scalar[option] = value
            } else {
                result.repeated[option, default: []].append(value)
            }
            index += 2
        }
        return result
    }

    private static func boolean(_ value: String, option: String) throws -> Bool {
        switch value {
        case "true": return true
        case "false": return false
        default: throw Failure("\(option) must be true or false")
        }
    }

    private static func slug(_ canonical: String) throws -> String {
        var value = ""
        for character in canonical.lowercased() {
            if character.isLetter || character.isNumber {
                value.append(character)
            } else if !value.isEmpty && value.last != "-" {
                value.append("-")
            }
        }
        while value.last == "-" { value.removeLast() }
        guard !value.isEmpty, value.count <= 64 else { throw Failure("canonical-derived ID is blank or too long; provide --id") }
        return value
    }

    private static func termKey(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func isProfileOption(_ value: String) -> Bool {
        value == "--profile" || value == "--profiles" || value.hasPrefix("--profile=") || value.hasPrefix("--profiles=")
    }

    private static func encode<T: Encodable>(_ value: T, snakeCase: Bool = true) throws -> String {
        let encoder = JSONEncoder()
        if snakeCase { encoder.keyEncodingStrategy = .convertToSnakeCase }
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private static let missingDictionaryWarning = "No saved dictionary. Dictionary rules are disabled."

    private static let rootHelp = """
    sr dictionary [--file <path>] <command>

      path
      list [--json]
      add <canonical> [--id id] [--alias a]...
      update <id> [--canonical s] [--enabled true|false] [--suggest-similar true|false]
      alias add|remove <id> <variant>...
      remove <id>
      normalize --text <string> [--suggest-similar] [--suggest-repairs] [--no-cleanup] [--json]
      validate
      lint [--json]

    The dictionary is global. --file must precede the subcommand. Help and reads never create starter entries.
    """

    private static func help(for arguments: [String]) -> String {
        var tokens = arguments[...]
        while tokens.first == "--file" {
            tokens = tokens.dropFirst(min(2, tokens.count))
        }
        guard let command = tokens.first else { return rootHelp }
        switch command {
        case "path": return "usage: sr dictionary [--file <path>] path"
        case "list": return "usage: sr dictionary [--file <path>] list [--json]"
        case "add": return "usage: sr dictionary [--file <path>] add <canonical> [--id id] [--alias a]..."
        case "update": return "usage: sr dictionary [--file <path>] update <id> [--canonical s] [--enabled true|false] [--suggest-similar true|false]"
        case "alias":
            if tokens.dropFirst().first == "add" { return "usage: sr dictionary [--file <path>] alias add <id> <variant>..." }
            if tokens.dropFirst().first == "remove" { return "usage: sr dictionary [--file <path>] alias remove <id> <variant>..." }
            return "usage: sr dictionary [--file <path>] alias add|remove <id> <variant>..."
        case "remove": return "usage: sr dictionary [--file <path>] remove <id>"
        case "normalize": return "usage: sr dictionary [--file <path>] normalize --text <string> [--suggest-similar] [--suggest-repairs] [--no-cleanup] [--json]"
        case "validate": return "usage: sr dictionary [--file <path>] validate"
        case "lint": return "usage: sr dictionary [--file <path>] lint [--json]"
        default: return rootHelp
        }
    }
}
