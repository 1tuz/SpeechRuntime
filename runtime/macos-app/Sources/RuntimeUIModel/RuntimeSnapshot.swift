import Foundation

/// Mirrors the existing /health contract. Unknown counters stay absent, not zero.
public struct RuntimeSnapshot: Decodable, Sendable {
    public let ok: Bool
    public let version: String?
    public let streams: Int?
    public let uptime: Double?
    public let memory: Memory?
    public let worker: Worker?
    public let tts: Sidecar?
    public let server: Server?
    public let defaultModel: String?
    enum CodingKeys: String, CodingKey {
        case ok, version, streams, memory, worker, tts, server
        case uptime = "uptime_s"
        case defaultModel = "default_model"
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        ok = try values.decode(Bool.self, forKey: .ok)
        version = try values.decodeIfPresent(String.self, forKey: .version)
        streams = try values.decodeIfPresent(Int.self, forKey: .streams)
        uptime = try values.decodeIfPresent(Double.self, forKey: .uptime)
        memory = try values.decodeIfPresent(Memory.self, forKey: .memory)
        worker = try values.decodeIfPresent(Worker.self, forKey: .worker)
        // Sidecar fields are additive; missing data must not prevent health decoding.
        tts = try? values.decode(Sidecar.self, forKey: .tts)
        server = try? values.decode(Server.self, forKey: .server)
        // Legacy daemons have no selection field; use the current app default.
        // Explicit null in the new contract stays unselected.
        if values.contains(.defaultModel) {
            defaultModel = try values.decodeIfPresent(String.self, forKey: .defaultModel)
        } else {
            defaultModel = ASRModelDescriptor.defaultID
        }
    }

    public struct Sidecar: Decodable, Sendable {
        public let pid: Int32?
        public let loaded: Bool?
    }

    public struct Server: Decodable, Sendable {
        public let bindAddress: String?
        public let port: Int?
        public let basePath: String?
        public let endpoint: String?
        public let authRequired: Bool?
        public let healthAuthRequired: Bool?
        public let authConfigured: Bool?
        public let corsAllowedOrigins: [String]?

        enum CodingKeys: String, CodingKey {
            case bindAddress = "bind_address"
            case port, endpoint
            case basePath = "base_path"
            case authRequired = "auth_required"
            case healthAuthRequired = "health_auth_required"
            case authConfigured = "auth_configured"
            case corsAllowedOrigins = "cors_allowed_origins"
        }
    }

    public struct Memory: Decodable, Sendable {
        public let pid: Int32?
        public let resident: UInt64?
        public let footprint: UInt64?
        public let neural: UInt64?
        enum CodingKeys: String, CodingKey {
            case pid
            case resident = "resident_bytes"
            case footprint = "phys_footprint_bytes"
            case neural = "neural_bytes"
        }
    }
    public struct Worker: Decodable, Sendable {
        public let pid: Int32?
        public let restarts: Int?
        public let error: String?
        public let memory: Memory?
        public let models: [Model]?
    }
    public struct Model: Decodable, Sendable {
        public let model: String
        public let loaded: Bool?
        public let loading: Bool?
        public let device: String?
        public let inflight: Int?
        public let interactive: Int?
        public let batch: Int?
        public let done: Int?
        enum CodingKeys: String, CodingKey {
            case model, loaded, loading, device, inflight, done
            case interactive = "queued_interactive"
            case batch = "queued_batch"
        }
    }
    public var selectedModel: Model? { worker?.models?.first { $0.model == defaultModel } }
    public var modelLoaded: Bool { selectedModel?.loaded == true }
    public var modelLoading: Bool { selectedModel?.loading == true }
    public var processing: Bool { worker?.models?.contains { ($0.inflight ?? 0) > 0 } == true }
    public var hasWorker: Bool { (worker?.pid ?? 0) > 0 && worker?.error == nil }
}

public enum ModelSpec {
    public static let id = "parakeet-ultra"
    public static let filename = "parakeet-ultra-Q8_0.gguf"
    public static let repository = "handy-computer/parakeet-ultra-gguf"
    public static let revision = "a1539be1b849ea7463b88343e5277b373d0c4ea9"
    public static let expectedBytes: Int64 = 740_363_168
    public static let fileURL = URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(filename)")!
    public static let metadataURL = URL(string: "https://huggingface.co/api/models/\(repository)/tree/\(revision)")!
}

/// Shared catalog metadata for the models the app can install and select.
/// Runtime state and available actions are supplied by the app from installed
/// files and the current service snapshot.
public struct ASRModelDescriptor: Sendable, Identifiable, Hashable {
    public let id: String
    public let name: String
    public let purposeKey: String
    public let expectedBytes: Int64
    public let filename: String
    public let defaultBackend: String
    public let isDefault: Bool

    public static let all: [ASRModelDescriptor] = [
        ASRModelDescriptor(id: GigaamModelSpec.id, name: "GigaAM v4 RNN-T Q8",
                           purposeKey: "asr.purpose.gigaam", expectedBytes: GigaamModelSpec.expectedBytes,
                           filename: GigaamModelSpec.filename, defaultBackend: "gpu", isDefault: true),
        ASRModelDescriptor(id: ModelSpec.id, name: "Parakeet Ultra Q8",
                           purposeKey: "asr.purpose.parakeet", expectedBytes: ModelSpec.expectedBytes,
                           filename: ModelSpec.filename, defaultBackend: "ane", isDefault: false),
        ASRModelDescriptor(id: TinyASRSpec.id, name: "tinyasr EN/RU/UK INT4",
                           purposeKey: "asr.purpose.tinyasr", expectedBytes: TinyASRSpec.compressedBytes,
                           filename: TinyASRSpec.filename, defaultBackend: "cpu", isDefault: false),
    ]

    public static let defaultID = GigaamModelSpec.id

    public static func model(id: String) -> ASRModelDescriptor? { all.first { $0.id == id } }
}

public enum TinyASRSpec {
    public static let id = "tinyasr-en-ru-uk"
    public static let filename = "model.tzf"
    public static let executable = "sr-tinyasr"
    public static let vad = "silero_vad.onnx"
    public static let revision = "bcf0eb100590d737f07952736d9391fa18d88c49"
    // Verified Git blob sizes: compressed recognizer plus compressed VAD, not RAM.
    public static let compressedBytes: Int64 = 33_400_935 + 1_936_861

    // Download pins for the in-app install. The compressed blobs live in the
    // pinned upstream commit; SHA-256 values were computed from the exact
    // bytes at that revision and cross-checked against the upstream Git blob
    // hashes b3c9fc7d8f0270eaeae847dfb85d43e81450308f (recognizer) and
    // a7c248644718ed29544de783889463a292995045 (VAD).
    public static let upstreamRepository = "dkaraush/tinyasr"
    public static let recognizerGzName = "en-ru-uk.tzf.gz"
    public static let vadGzName = "silero_vad.onnx.gz"
    public static let recognizerCompressedBytes: Int64 = 33_400_935
    public static let vadCompressedBytes: Int64 = 1_936_861
    public static let recognizerSha256 = "5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53"
    public static let vadSha256 = "4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13"
    public static let recognizerURL = URL(string: "https://raw.githubusercontent.com/\(upstreamRepository)/\(revision)/models/\(recognizerGzName)")!
    public static let vadURL = URL(string: "https://raw.githubusercontent.com/\(upstreamRepository)/\(revision)/models/\(vadGzName)")!
    // GPL helper binary built and attached by the `tinyasr-helper` CI job.
    // Verified by a `.sha256` sidecar published next to the archive.
    public static let helperArchiveName = "sr-tinyasr-arm64.tar.gz"
    public static let helperChecksumName = "sr-tinyasr-arm64.tar.gz.sha256"
    public static let licenseName = "LICENSE"
    public static let noticeName = "NOTICE.md"
    /// Archive members the app extracts; anything else is rejected.
    public static let helperArchiveMembers = [executable, licenseName, noticeName]
}

/// The published Q8 artifact is pinned by URL, size and SHA-256.
public enum GigaamModelSpec {
    public static let id = "gigaam-v4-rnnt"
    public static let filename = "gigaam-v4-rnnt-e2e-q8.gguf"
    public static let architecture = "gigaam_v4"
    public static let expectedBytes: Int64 = 277_161_120
    public static let sha256 = "84a20c7b77124813ebaf301488730bc43e72c4c981d2ac6f6dcb6dfffc292abb"
    public static let downloadURL = URL(string: "https://github.com/1tuz/SpeechRuntime/releases/download/model-gigaam-v4-q8/gigaam-v4-rnnt-e2e-q8.gguf")!
    public static func matchesPublishedAsset(size: Int64, sha256: String) -> Bool {
        size == expectedBytes && sha256 == self.sha256
    }
}

/// CPU in Activity Monitor units: 100% = one fully occupied logical core.
/// Account for pid reuse / worker restart and never turn a missing sample into 0%.
public struct CPURate: Sendable {
    private var last: (identity: String, time: Double, nanos: UInt64)?
    public init() {}
    public mutating func sample(identity: String, time: Double, totalNanos: UInt64) -> Double? {
        defer { last = (identity, time, totalNanos) }
        guard let old = last, old.identity == identity,
              time > old.time, totalNanos >= old.nanos else { return nil }
        return Double(totalNanos - old.nanos) / 1_000_000_000 / (time - old.time) * 100
    }
}

public enum RuntimeFiles {
    public static func agentPlist(binary: String, worker: String, config: String, token: String, label: String, idleSeconds: Int = 900) -> [String: Any] {
        [
            "Label": label,
            "ProgramArguments": [binary, "--config", config, "--token-file", token, "--worker", worker, "--idle-unload", String(idleSeconds)],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "ThrottleInterval": 10,
            "ProcessType": "Adaptive",
            "StandardOutPath": "/dev/null",
            "StandardErrorPath": "/dev/null",
        ]
    }
    public static func modelConfig(path: String, idleSeconds: Int = 900) -> [String: Any] {
        ["port": 8477, "idleUnloadSeconds": idleSeconds, "batchChunkMs": 10_000,
         "defaultModel": GigaamModelSpec.id,
         "models": [GigaamModelSpec.id: ["path": path, "backend": "ane", "languages": ["ru"]]]]
    }

    /// Update managed paths only when adding an entry. Preserve per-model
    /// settings, additional models, and optional TTS/diarization configuration.
    public static func mergingModelConfig(_ existing: [String: Any],
                                         parakeetPath: String?, idleSeconds: Int) -> [String: Any] {
        var result = existing
        if result["port"] == nil { result["port"] = 8477 }
        if result["batchChunkMs"] == nil { result["batchChunkMs"] = 10_000 }
        result["idleUnloadSeconds"] = idleSeconds
        var models = result["models"] as? [String: Any] ?? [:]
        if let parakeetPath, models[ModelSpec.id] == nil {
            models[ModelSpec.id] = ["path": parakeetPath, "backend": "ane", "languages": ["ru", "en"]]
        }
        result["models"] = models
        if result["defaultModel"] == nil {
            if models[GigaamModelSpec.id] != nil { result["defaultModel"] = GigaamModelSpec.id }
            else if models[ModelSpec.id] != nil { result["defaultModel"] = ModelSpec.id }
            else { result["defaultModel"] = NSNull() }
        }
        return result
    }
}
