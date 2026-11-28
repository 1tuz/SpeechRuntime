import Foundation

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

public struct RuntimeConfig: Sendable {
    public var port: UInt16 = 8477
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
    /// Explicit GGUF override for forced alignment. Empty means the managed
    /// optional component path.
    public var alignmentModel: String = ""
    public var alignmentBackend: String = "gpu"
    /// NDJSON `sr-enhance` sidecar for speech enhancement. One process
    /// serves every client of this runtime.
    public var enhancementBinary: String = ""
    /// Explicit `.mlmodelc` bundle-directory override. Empty means the
    /// managed optional component path.
    public var enhancementModel: String = ""

    /// Decodes with every top-level key optional: a partial JSON config falls
    /// back to the defaults above (synthesised Codable would require all keys
    /// to be optional types, which leaks into every caller).
    public init(jsonObject: [String: Any]) {
        port = (jsonObject["port"] as? NSNumber)?.uint16Value ?? 8477
        idleUnloadSeconds = (jsonObject["idleUnloadSeconds"] as? NSNumber)?.intValue ?? 900
        batchChunkMs = (jsonObject["batchChunkMs"] as? NSNumber)?.intValue ?? 10_000
        if let rawModels = jsonObject["models"] as? [String: [String: Any]] {
            models = rawModels.mapValues(ModelEntry.init(jsonObject:))
        }
        if jsonObject.keys.contains("defaultModel") {
            defaultModel = jsonObject["defaultModel"] as? String
        } else {
            defaultModel = models["parakeet-ultra"] == nil ? nil : "parakeet-ultra"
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
        if let alignment = jsonObject["alignment"] as? [String: Any] {
            alignmentModel = alignment["model"] as? String ?? ""
            alignmentBackend = alignment["backend"] as? String ?? "gpu"
        }
        if let enhancement = jsonObject["enhancement"] as? [String: Any] {
            enhancementBinary = enhancement["binary"] as? String ?? ""
            enhancementModel = enhancement["model"] as? String ?? ""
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
        var config = RuntimeConfig(jsonObject: top)
        guard config.batchChunkMs > 0 else {
            throw RuntimeError.message("batchChunkMs must be > 0, got \(config.batchChunkMs)")
        }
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
        config.alignmentModel = (config.alignmentModel as NSString).expandingTildeInPath
        config.enhancementBinary = (config.enhancementBinary as NSString).expandingTildeInPath
        config.enhancementModel = (config.enhancementModel as NSString).expandingTildeInPath
        return config
    }
}

public enum Paths {
    public static var support: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SpeechRuntime", isDirectory: true)
    }

    public static var token: URL { support.appendingPathComponent("token") }
    public static var config: URL { support.appendingPathComponent("config.json") }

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

    /// Managed single-file optional forced-alignment asset (GigaAM Multilingual CTC, Q8_0).
    public static var alignmentModel: URL {
        optionalModels.appendingPathComponent("forced-alignment-gigaam-multilingual-large-ctc-Q8_0.gguf")
    }

    /// Managed LocalVQE component: the compiled CoreML bundle lives inside this directory.
    public static var localVqe: URL {
        optionalModels.appendingPathComponent("local-vqe", isDirectory: true)
    }

    public static var localVqeModel: URL {
        localVqe.appendingPathComponent("localvqe-v1.3-4.8M-16ms.mlmodelc", isDirectory: true)
    }

    /// Sibling of the component directory, held LOCK_EX|LOCK_NB by the daemon for
    /// the whole time the model is resident so a publish or remove cannot race it.
    public static var localVqeLock: URL {
        optionalModels.appendingPathComponent("local-vqe.lock")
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

    /// Mirrors `workerBinary()`: env override, then the `.app` payload, then a
    /// sibling of the daemon executable.
    public static func enhanceBinary() -> String {
        if let explicit = ProcessInfo.processInfo.environment["SPEECH_RUNTIME_ENHANCE_BINARY"] {
            return explicit
        }
        let nextToDaemon = Bundle.main.bundlePath
        if nextToDaemon.hasSuffix(".app") {
            return nextToDaemon + "/Contents/MacOS/sr-enhance"
        }
        let directory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        return directory.appendingPathComponent("sr-enhance").path
    }
}
