import Foundation
import Darwin

public struct ModelEntry: Sendable {
    public var path: String
    public var backend: String?
    public var languages: [String]?
    public var notes: String?

    init(jsonObject: [String: Any]) {
        path = (jsonObject["path"] as? String) ?? ""
        backend = jsonObject["backend"] as? String
        languages = jsonObject["languages"] as? [String]
        notes = jsonObject["notes"] as? String
    }
}

public struct TtsModelEntry: Sendable {
    public var engine: String
    public var modelId: String
    public var displayName: String?
    public var sampleRate: Int
    public var variants: [String]

    init(jsonObject: [String: Any]) {
        engine = (jsonObject["engine"] as? String) ?? ""
        modelId = (jsonObject["modelId"] as? String) ?? ""
        displayName = jsonObject["displayName"] as? String
        sampleRate = (jsonObject["sampleRate"] as? NSNumber)?.intValue ?? 24_000
        variants = jsonObject["variants"] as? [String] ?? []
    }
}

public struct APIProtocolRoute: Sendable {
    public let target: String
    /// External field name to canonical field name.
    public let requestFields: [String: String]
    /// Canonical field name to external field name.
    public let responseFields: [String: String]

    public init(target: String, requestFields: [String: String], responseFields: [String: String]) {
        self.target = target
        self.requestFields = requestFields
        self.responseFields = responseFields
    }

    init(jsonObject: [String: Any]) {
        self.init(
            target: jsonObject["target"] as? String ?? "",
            requestFields: jsonObject["requestFields"] as? [String: String] ?? [:],
            responseFields: jsonObject["responseFields"] as? [String: String] ?? [:]
        )
    }
}

public struct ActiveServerEndpoint: Codable, Sendable {
    public let bindAddress: String
    public let port: UInt16
    public let basePath: String
    public let processID: Int32

    public init(bindAddress: String, port: UInt16, basePath: String, processID: Int32) {
        self.bindAddress = bindAddress
        self.port = port
        self.basePath = basePath
        self.processID = processID
    }

    public var url: URL? {
        let host: String
        switch bindAddress {
        case "0.0.0.0", "*": host = "127.0.0.1"
        case "::": host = "::1"
        default: host = bindAddress.contains(":") && !bindAddress.hasPrefix("[")
            ? "[\(bindAddress)]" : bindAddress
        }
        let normalizedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        var components = URLComponents()
        components.scheme = "http"
        components.host = normalizedHost
        components.port = Int(port)
        components.path = basePath
        return components.url
    }
}

public struct RuntimeConfig: Sendable {
    public var port: UInt16 = 8477
    /// HTTP listener settings. `port` remains the legacy config key; a nested
    /// server.port takes precedence when present.
    public var bindAddress: String = "127.0.0.1"
    public var basePath: String = ""
    public var corsAllowedOrigins: [String] = []
    /// Public route aliases, keyed as `METHOD /path` and targeting an existing path.
    public var routeAliases: [String: String] = [:]
    /// Named, flat JSON field mappings. Keys are profile names (`native`/`openai`),
    /// values are route-key to target/field-map declarations.
    public var protocolProfiles: [String: [String: APIProtocolRoute]] = [:]

    private static let canonicalRouteKeys: Set<String> = [
        "GET /health", "GET /v1/models", "GET /v1/diarization", "POST /v1/models/load",
        "POST /v1/models/unload", "POST /v1/models/select", "POST /v1/audio/transcriptions",
        "POST /v1/audio/turn", "GET /v1/audio/features", "POST /v1/audio/diarization",
        "POST /v1/audio/enhance", "POST /v1/enhance/streams", "POST /v1/enhance/streams/audio",
        "POST /v1/enhance/streams/end", "DELETE /v1/enhance/streams", "POST /v1/streams",
        "POST /v1/streams/audio", "POST /v1/streams/end", "GET /v1/streams/events",
        "DELETE /v1/streams", "GET /v1/tts/models", "POST /v1/tts/models/load",
        "POST /v1/tts/models/unload", "GET /v1/tts/voices", "POST /v1/tts/voices",
        "DELETE /v1/tts/voices", "POST /v1/tts/synthesize", "POST /v1/tts/cancel",
        "POST /v1/text/postprocess", "POST /v1/text/normalize", "POST /v1/text/format",
        "POST /v1/maintenance/drain",
    ]

    public static func isCanonicalRoute(method: String, path: String) -> Bool {
        canonicalRouteKeys.contains("\(method) \(path)")
    }

    public var bindIsLoopback: Bool {
        Self.isLoopbackAddress(bindAddress)
    }

    public static func isLoopbackAddress(_ value: String) -> Bool {
        if value == "localhost" { return true }
        var ipv4 = in_addr()
        if value.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 {
            return (withUnsafeBytes(of: ipv4.s_addr) { Array($0) }.first == 127)
        }
        var ipv6 = in6_addr()
        if value.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 {
            return withUnsafeBytes(of: ipv6) { bytes in
                bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1
            }
        }
        return false
    }
    public var idleUnloadSeconds: Int = 900
    /// Max length of one part when a long batch transcription is split, ms.
    /// Interactive requests are never split.
    public var batchChunkMs: Int = 10_000
    public var models: [String: ModelEntry] = [:]
    /// Resolved only when a client explicitly asks for `runtime-default`.
    /// Exact model IDs never follow this preference.
    public var defaultModel: String?
    /// Separate optional Wavo 0.6 CLI for post-transcription Nemotron only.
    /// Never changes the resident ASR worker.
    public var diarizationBinary: String = ""
    /// Explicit GGUF override. Empty means the managed optional component path.
    public var diarizationModel: String = ""
    public var diarizationBackend: String = "cpu"
    /// NDJSON `soniqo-tts-sidecar` that owns the resident TTS model. One
    /// process serves every client of this runtime.
    public var ttsBinary: String = ""
    public var ttsModels: [String: TtsModelEntry] = [:]

    /// Decodes with every top-level key optional: a partial JSON config falls
    /// back to the defaults above (synthesised Codable would require all keys
    /// to be optional types, which leaks into every caller).
    public init(jsonObject: [String: Any]) {
        port = (jsonObject["port"] as? NSNumber)?.uint16Value ?? 8477
        if let server = jsonObject["server"] as? [String: Any] {
            port = (server["port"] as? NSNumber)?.uint16Value ?? port
            bindAddress = server["bindAddress"] as? String ?? "127.0.0.1"
            basePath = server["basePath"] as? String ?? ""
            routeAliases = server["routes"] as? [String: String] ?? [:]
            if let profiles = server["profiles"] as? [String: [String: [String: Any]]] {
                protocolProfiles = profiles.mapValues { routes in
                    routes.mapValues(APIProtocolRoute.init(jsonObject:))
                }
            }
            let cors = server["cors"] as? [String: Any] ?? [:]
            corsAllowedOrigins = cors["allowedOrigins"] as? [String] ?? []
        }
        idleUnloadSeconds = (jsonObject["idleUnloadSeconds"] as? NSNumber)?.intValue ?? 900
        batchChunkMs = (jsonObject["batchChunkMs"] as? NSNumber)?.intValue ?? 10_000
        if let rawModels = jsonObject["models"] as? [String: [String: Any]] {
            models = rawModels.mapValues(ModelEntry.init(jsonObject:))
        }
        if jsonObject.keys.contains("defaultModel") {
            defaultModel = jsonObject["defaultModel"] as? String
        } else {
            // Migration for configs written before `defaultModel` existed:
            // prefer the currently recommended GigaAM model when installed,
            // otherwise retain the historical Parakeet default.
            if models["gigaam-v4-rnnt"] != nil { defaultModel = "gigaam-v4-rnnt" }
            else { defaultModel = models["parakeet-ultra"] == nil ? nil : "parakeet-ultra" }
        }
        if let diarization = jsonObject["diarization"] as? [String: Any] {
            diarizationBinary = diarization["binary"] as? String ?? ""
            diarizationModel = diarization["model"] as? String ?? ""
            diarizationBackend = diarization["backend"] as? String ?? "cpu"
        }
        if let tts = jsonObject["tts"] as? [String: Any] {
            ttsBinary = tts["binary"] as? String ?? ""
            if let rawModels = tts["models"] as? [String: [String: Any]] {
                ttsModels = rawModels.mapValues(TtsModelEntry.init(jsonObject:))
            }
        }
    }

    public static func load(at url: URL) throws -> RuntimeConfig {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw RuntimeError.message("no config at \(url.path); write one with {\"models\":{...}}")
        }
        let data = try Data(contentsOf: url)
        let object = try JSONSerialization.jsonObject(with: data, options: [])
        guard let top = object as? [String: Any] else {
            throw RuntimeError.message("config root must be a JSON object")
        }
        if let legacyPort = top["port"] { try validatePort(legacyPort, key: "port") }
        if let rawServer = top["server"] {
            guard let server = rawServer as? [String: Any] else {
                throw RuntimeError.message("server must be a JSON object")
            }
            if let port = server["port"] { try validatePort(port, key: "server.port") }
        }
        var config = RuntimeConfig(jsonObject: top)
        guard config.batchChunkMs > 0 else {
            throw RuntimeError.message("batchChunkMs must be > 0, got \(config.batchChunkMs)")
        }
        try validateServerSettings(bindAddress: config.bindAddress, port: Int(config.port),
                                   basePath: config.basePath, corsAllowedOrigins: config.corsAllowedOrigins,
                                   routeAliases: config.routeAliases, protocolProfiles: config.protocolProfiles)
        if let selected = config.defaultModel, config.models[selected] == nil {
            throw RuntimeError.message("defaultModel \(selected) is not declared in models")
        }
        config.models = config.models.mapValues { entry in
            var entry = entry
            entry.path = (entry.path as NSString).expandingTildeInPath
            return entry
        }
        config.ttsBinary = (config.ttsBinary as NSString).expandingTildeInPath
        config.diarizationBinary = (config.diarizationBinary as NSString).expandingTildeInPath
        config.diarizationModel = (config.diarizationModel as NSString).expandingTildeInPath
        return config
    }

    public static func validateServerSettings(bindAddress: String, port: Int, basePath: String,
                                              corsAllowedOrigins: [String], routeAliases: [String: String],
                                              protocolProfiles: [String: [String: APIProtocolRoute]] = [:]) throws {
        guard !bindAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RuntimeError.message("server.bindAddress must not be empty")
        }
        guard (1...65535).contains(port) else { throw RuntimeError.message("server.port must be from 1 to 65535") }
        guard basePath.isEmpty || (basePath.hasPrefix("/") && !basePath.hasSuffix("/") && !basePath.contains("..")) else {
            throw RuntimeError.message("server.basePath must be empty or an absolute path without a trailing slash")
        }
        for (alias, target) in routeAliases {
            let parts = alias.split(separator: " ")
            guard parts.count == 2, ["GET", "POST", "DELETE"].contains(String(parts[0])),
                  target.hasPrefix("/"), !alias.contains(".."), !target.contains(".."), !target.hasSuffix("/"),
                  !Self.canonicalRouteKeys.contains(alias),
                  Self.canonicalRouteKeys.contains("\(parts[0]) \(target)"),
                  routeAliases["\(parts[0]) \(target)"] == nil else {
                throw RuntimeError.message("server.routes entries must map 'METHOD /path' to an absolute path")
            }
        }
        for origin in corsAllowedOrigins where origin == "*" {
            throw RuntimeError.message("wildcard CORS origins are not allowed with bearer authentication")
        }
        var seenProfilePaths = Set<String>()
        let allowedFields: [String: Set<String>] = [
            "POST /v1/text/format": ["text", "segments", "cleanup", "paragraph_pause_ms", "apply_dictionary"],
            "POST /v1/text/normalize": ["text", "cleanup", "suggest_similar", "suggest_repairs"],
            "POST /v1/text/postprocess": ["text", "cleanup", "rules"],
        ]
        let allowedResponseFields: [String: Set<String>] = [
            "POST /v1/text/format": ["raw_text", "formatted_text", "segments", "dictionary_revision", "edits", "warnings"],
            "POST /v1/text/normalize": ["raw_text", "text", "dictionary_revision", "edits", "suggestions", "warnings", "dictionary_etag"],
            "POST /v1/text/postprocess": ["text"],
        ]
        for (profile, routes) in protocolProfiles {
            guard ["native", "openai"].contains(profile) else {
                throw RuntimeError.message("server.profiles only supports native and openai")
            }
            for (routeKey, mapping) in routes {
                let parts = routeKey.split(separator: " ")
                guard parts.count == 2, ["GET", "POST", "DELETE"].contains(String(parts[0])),
                      parts[1].hasPrefix("/"), !routeKey.contains(".."), !routeKey.hasSuffix("/"),
                      !mapping.target.isEmpty, Self.canonicalRouteKeys.contains("\(parts[0]) \(mapping.target)"),
                      !Self.canonicalRouteKeys.contains(routeKey),
                      !routeAliases.keys.contains("\(parts[0]) \(parts[1])"),
                      seenProfilePaths.insert("\(parts[0]) \(parts[1])").inserted,
                      let fields = allowedFields["\(parts[0]) \(mapping.target)"],
                      let responseFields = allowedResponseFields["\(parts[0]) \(mapping.target)"],
                      mapping.requestFields.values.allSatisfy(fields.contains),
                      mapping.responseFields.keys.allSatisfy(responseFields.contains),
                      mapping.requestFields.keys.allSatisfy({ !$0.isEmpty }),
                      mapping.responseFields.values.allSatisfy({ !$0.isEmpty }),
                      Set(mapping.requestFields.values).count == mapping.requestFields.count,
                      Set(mapping.responseFields.values).count == mapping.responseFields.count else {
                    throw RuntimeError.message("invalid server.profiles route or field mapping")
                }
            }
        }
    }

    private static func validatePort(_ raw: Any, key: String) throws {
        guard let number = raw as? NSNumber else { throw RuntimeError.message("\(key) must be an integer from 1 to 65535") }
        let value = number.doubleValue
        guard value.isFinite, value.rounded(.towardZero) == value, (1...65535).contains(value) else {
            throw RuntimeError.message("\(key) must be an integer from 1 to 65535")
        }
    }
}

public enum Paths {
    public static var support: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SpeechRuntime", isDirectory: true)
    }

    public static var token: URL { support.appendingPathComponent("token") }
    public static var config: URL { support.appendingPathComponent("config.json") }
    public static var activeServer: URL { support.appendingPathComponent("active-server.json") }

    public static func writeActiveServer(_ endpoint: ActiveServerEndpoint) throws {
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(endpoint)
        try data.write(to: activeServer, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: activeServer.path)
    }

    /// Canonical location of the optional managed Nemotron components. Never
    /// created implicitly: source/GET availability probes only stat these paths.
    public static var optionalModels: URL {
        support.appendingPathComponent("OptionalModels", isDirectory: true)
    }

    public static var nemotronDiarization: URL {
        optionalModels.appendingPathComponent("nemotron-diarization", isDirectory: true)
    }

    public static var diarizationBinaryPath: URL { nemotronDiarization.appendingPathComponent("wavo") }
    public static var diarizationModelPath: URL { nemotronDiarization.appendingPathComponent("model.gguf") }

    /// Managed single-file optional assets. The installer prefixes the component
    /// id, so the on-disk name is `smart-turn-smart-turn-v3.2-cpu.onnx`.
    public static var smartTurnModel: URL {
        optionalModels.appendingPathComponent("smart-turn-smart-turn-v3.2-cpu.onnx")
    }

    /// Sibling of the component directory. The flock LOCK_EX|LOCK_NB holder
    /// publishes, removes or invokes the managed components.
    public static var diarizationLock: URL {
        optionalModels.appendingPathComponent("nemotron-diarization.lock")
    }

    public static var log: URL { support.appendingPathComponent("daemon.log") }

    public static func workerBinary() -> String {
        if let explicit = ProcessInfo.processInfo.environment["SPEECH_RUNTIME_WORKER"] {
            return explicit
        }
        let nextToDaemon = Bundle.main.bundlePath
        if nextToDaemon.hasSuffix(".app") {
            return nextToDaemon + "/Contents/MacOS/sr-worker"
        }
        let directory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        return directory.appendingPathComponent("sr-worker").path
    }

}
