import CoreFoundation
import AVFoundation
import Foundation
import SpeechTextTools

/// HTTP surface. Kept deliberately small: models, one-shot transcription, streaming sessions and
/// health. Every response is JSON; audio goes in as a body, never in a URL.
public struct Router: Sendable {
    public let token: AuthToken
    public let worker: WorkerClient
    public let config: @Sendable () -> RuntimeConfig
    public let idle: IdlePolicy
    public let tts: TtsHost
    public let voices: VoiceStore
    public let enhance: EnhanceHost
    public let diarization = DiarizationHost()
    public let startedAt = Date()
    public let log: @Sendable (String) -> Void
    private let sessions = SessionTable()
    private let selection: ModelSelection
    let dictionaryStore: DictionaryStore

    public init(
        token: AuthToken,
        worker: WorkerClient,
        config: @escaping @Sendable () -> RuntimeConfig,
        idle: IdlePolicy,
        tts: TtsHost = TtsHost(binaryPath: "", log: { _ in }),
        voices: VoiceStore = VoiceStore(),
        enhance: EnhanceHost = EnhanceHost(binaryPath: "", log: { _ in }),
        configURL: URL? = nil,
        dictionaryStore: DictionaryStore = DictionaryStore(),
        log: @escaping @Sendable (String) -> Void
    ) {
        self.token = token
        self.worker = worker
        self.config = config
        self.idle = idle
        self.tts = tts
        self.voices = voices
        self.enhance = enhance
        self.selection = ModelSelection(model: config().defaultModel, configURL: configURL)
        self.dictionaryStore = dictionaryStore
        self.log = log
    }

    public func handle(_ request: HTTPRequest) async -> HTTPResponse {
        guard request.path == "/health" || token.matches(request.headers["authorization"]) else {
            return .error("missing or invalid bearer token", status: 401)
        }
        do {
            switch (request.method, request.path) {
            case ("GET", "/health"): return try await health()
            case ("GET", "/v1/models"): return try await models()
            case ("GET", "/v1/diarization"): return diarizationCapabilities()
            case ("POST", "/v1/models/load"): return try await load(request)
            case ("POST", "/v1/models/unload"): return try await unload(request)
            case ("POST", "/v1/models/select"): return try await selectModel(request)
            case ("POST", "/v1/audio/transcriptions"): return try await transcribe(request)
            case ("POST", "/v1/audio/turn"): return try await turn(request)
            case ("GET", "/v1/audio/features"): return await audioFeatures()
            case ("POST", "/v1/audio/diarization"): return try await diarize(request)
            case ("POST", "/v1/audio/align"): return try await align(request)
            case ("POST", "/v1/audio/enhance"): return try await enhance(request)
            case ("POST", "/v1/enhance/streams"): return try await enhanceStreamOpen(request)
            case ("POST", "/v1/enhance/streams/audio"): return try await enhanceStreamAudio(request)
            case ("POST", "/v1/enhance/streams/end"): return try await enhanceStreamEnd(request)
            case ("DELETE", "/v1/enhance/streams"): return try await enhanceStreamCancel(request)
            case ("POST", "/v1/streams"): return try await openStream(request)
            case ("POST", "/v1/streams/audio"): return try await streamAudio(request)
            case ("POST", "/v1/streams/end"): return try await endStream(request)
            case ("GET", "/v1/streams/events"): return try await streamEvents(request)
            case ("DELETE", "/v1/streams"): return try await cancelStream(request)
            case ("GET", "/v1/tts/models"): return try await ttsModels()
            case ("POST", "/v1/tts/models/load"): return try await ttsLoad(request)
            case ("POST", "/v1/tts/models/unload"): return try await ttsUnload(request)
            case ("GET", "/v1/tts/voices"): return .json(["voices": await voices.list()])
            case ("POST", "/v1/tts/voices"): return try await ttsRegisterVoice(request)
            case ("DELETE", "/v1/tts/voices"): return try await ttsDeleteVoice(request)
            case ("POST", "/v1/tts/synthesize"): return try await ttsSynthesize(request)
            case ("POST", "/v1/tts/cancel"): return try await ttsCancel(request)
            case ("POST", "/v1/text/postprocess"): return try await textPostProcess(request)
            case ("POST", "/v1/text/normalize"): return await normalizeText(request)
            default: return .error("no route for \(request.method) \(request.path)", status: 404)
            }
        } catch let error as ResourceLimitError {
            return .resourceLimit(error)
        } catch let error as RuntimeError {
            return .error(error.description, status: 400)
        } catch let loss as WorkerClient.WorkerLoss {
            return .error(loss.description, status: 400)
        } catch {
            return .error("\(error)", status: 500)
        }
    }

    // MARK: - Models

    private func health() async throws -> HTTPResponse {
        var workerState: [String: Any] = [
            "pid": await worker.pid ?? -1,
            "restarts": await worker.restartCount,
        ]
        let internals = await worker.internals()
        workerState["pending_replies"] = internals.pendingReplies
        workerState["event_waiters"] = internals.eventWaiters
        workerState["session_buffers"] = internals.sessionBuffers
        workerState["retired_sessions"] = internals.retiredSessions
        do {
            let stats = try await worker.stats()
            workerState["models"] = stats["models"] ?? []
            workerState["sessions"] = stats["sessions"] ?? 0
            workerState["ending_sessions"] = stats["ending_sessions"] ?? 0
            // The worker's own counters are reported by the worker: `task_vm_info` and
            // `rusage` for its pid are not visible from the daemon without a task port, so
            // copying them here is the only way `/health` can show the child's footprint.
            workerState["memory"] = stats["memory"] ?? [:]
            if let optional = stats["optional_models"] { workerState["optional_models"] = optional }
            workerState["generation"] = await worker.generation
        } catch {
            workerState["error"] = "\(error)"
        }
        let loading = await worker.loadingModels()
        var rows = workerState["models"] as? [[String: Any]] ?? []
        for index in rows.indices {
            rows[index]["loading"] = (rows[index]["model"] as? String).map(loading.contains) ?? false
        }
        let listed = Set(rows.compactMap { $0["model"] as? String })
        for model in loading.subtracting(listed).sorted() where config().models[model] != nil {
            rows.append(["model": model, "loaded": false, "loading": true])
        }
        if workerState["models"] != nil || !rows.isEmpty { workerState["models"] = rows }
        for id in await sessions.sweep(now: Date()) { await idle.streamClosed(id) }
        await worker.cleanup()
        return .json([
            "ok": true,
            "version": "0.1.0",
            "uptime_s": Int(Date().timeIntervalSince(startedAt)),
            "memory": MemoryReport.capture().json,
            "worker": workerState,
            "default_model": (await selection.model) as Any? ?? NSNull(),
            "streams": await sessions.activeCount(),
            "tts": (try? await tts.stats()) ?? ["loaded": false],
            "enhancement": await enhance.stats(),
        ])
    }

    /// Honest capability set of every declared model. It describes what the runtime already
    /// does, not a roadmap: batch one-shots and streaming sessions exist, finals arrive only
    /// after the endpointer decides the utterance is over (no interim hypotheses), tokens
    /// carry `start_ms` rather than word boundaries, and there is no streaming diarization.
    /// Apps read this from the listing instead
    /// of discovering the gaps by failure.
    static let capabilities: [String: Any] = [
        "batch_transcription": true,
        "streaming_sessions": true,
        "interim_results": false,
        "word_timestamps": false,
        "diarization": false,
    ]

    static func capabilities(for model: String) -> [String: Any] {
        var result = capabilities
        if model == "gigaam-v4-rnnt" {
            // Full-context RNNT runs on completed VAD utterances. Its token
            // emissions do not provide word alignment or interim hypotheses.
            result["word_timestamps"] = false
            result["native_streaming"] = false
        }
        return result
    }

    /// Per-route caps for the audio-carrying optional routes. A one-shot
    /// enhancement, a stream push and a meeting WAV are sent as base64 inside
    /// JSON, so 4/3 expansion applies: 128 MiB of raw body allows ~96 MiB of
    /// audio, which covers the 600 s one-shot limit with headroom. Alignment
    /// is capped at 25 s, so a 32 MiB body is ample. The global 256 MiB body
    /// cap and the timeouts of every other route stay untouched.
    static let diarizationBodyBytes = 128 * 1024 * 1024
    static let enhanceBodyBytes = 128 * 1024 * 1024
    static let alignBodyBytes = 32 * 1024 * 1024

    /// The body cap a route's `Content-Length` is checked against at parse time,
    /// before the body even arrives.
    static func bodyLimit(for method: String, path: String) -> Int {
        switch (method, path) {
        case ("POST", "/v1/text/normalize"):
            return 1_048_576
        case ("POST", "/v1/audio/diarization"):
            return diarizationBodyBytes
        case ("POST", "/v1/audio/enhance"), ("POST", "/v1/enhance/streams/audio"):
            return enhanceBodyBytes
        case ("POST", "/v1/audio/align"):
            return alignBodyBytes
        default:
            return HTTPServer.Limits.bodyBytes
        }
    }

    // MARK: - Text postprocess

    /// Shared transcript cleanup and exact dictionary substitution. The client sends only the
    /// ASR transcript and its effective enabled rules; the runtime owns the algorithm so apps
    /// do not each carry a second substituter. Response is exactly `{"text": ...}`.
    private func textPostProcess(_ request: HTTPRequest) async throws -> HTTPResponse {
        let body = try Self.body(request)
        guard let text = body["text"] as? String else {
            throw RuntimeError.message("field \"text\" is required")
        }
        guard text.count <= TextPostProcess.Limits.textCharacters else {
            throw RuntimeError.message("text is \(text.count) characters; the limit is \(TextPostProcess.Limits.textCharacters)")
        }
        let cleanup = (body["cleanup"] as? Bool) ?? false
        let rawRules = body["rules"] as? [[String: Any]] ?? []
        guard rawRules.count <= TextPostProcess.Limits.rules else {
            throw RuntimeError.message("rules count \(rawRules.count) exceeds the limit of \(TextPostProcess.Limits.rules)")
        }
        var rules: [TextPostProcess.Rule] = []
        rules.reserveCapacity(rawRules.count)
        for (index, raw) in rawRules.enumerated() {
            guard let spoken = raw["spoken"] as? String, let replacement = raw["replacement"] as? String else {
                throw RuntimeError.message("rule \(index) requires string fields \"spoken\" and \"replacement\"")
            }
            guard spoken.count <= TextPostProcess.Limits.ruleCharacters,
                  replacement.count <= TextPostProcess.Limits.ruleCharacters else {
                throw RuntimeError.message("rule \(index) exceeds \(TextPostProcess.Limits.ruleCharacters) characters per side")
            }
            let words = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
            guard words <= TextPostProcess.Limits.ruleWords else {
                throw RuntimeError.message("rule \(index) spoken side has \(words) words; the limit is \(TextPostProcess.Limits.ruleWords)")
            }
            rules.append(TextPostProcess.Rule(spoken: spoken, replacement: replacement))
        }
        let started = Date()
        let result = TextPostProcess.apply(text, rules: rules, cleanup: cleanup)
        log("text postprocess rules=\(rules.count) cleanup=\(cleanup) chars_in=\(text.count) chars_out=\(result.count) wall_ms=\(Int(Date().timeIntervalSince(started) * 1000))")
        return .json(["text": result])
    }

    private func models() async throws -> HTTPResponse {
        let configured = config().models
        let stats = (try? await worker.stats())?["models"] as? [[String: Any]] ?? []
        let loading = await worker.loadingModels()
        var loadedBy: [String: [String: Any]] = [:]
        for entry in stats {
            if let name = entry["model"] as? String { loadedBy[name] = entry }
        }
        var rows: [[String: Any]] = []
        for (name, entry) in configured.sorted(by: { $0.key < $1.key }) {
            var row: [String: Any] = [
                "model": name,
                "path": entry.path,
                "backend": entry.backend ?? "auto",
                "languages": entry.languages ?? [],
                "capabilities": Self.capabilities(for: name),
                "loading": loading.contains(name),
            ]
            if let live = loadedBy[name] {
                row["loaded"] = live["loaded"] ?? false
                row["device"] = live["device"] ?? NSNull()
                row["queued_interactive"] = live["queued_interactive"] ?? 0
                row["queued_batch"] = live["queued_batch"] ?? 0
                row["done"] = live["done"] ?? 0
            } else {
                row["loaded"] = false
            }
            rows.append(row)
        }
        let openAIModels = rows.compactMap { row -> [String: String]? in
            guard let id = row["model"] as? String else { return nil }
            return ["id": id, "object": "model"]
        }
        return .json([
            "models": rows,
            "data": openAIModels,
            "object": "list",
            "default_model": (await selection.model) as Any? ?? NSNull(),
        ])
    }

    private func selectModel(_ request: HTTPRequest) async throws -> HTTPResponse {
        let body = try Self.body(request)
        guard let model = body["model"] as? String, model != "runtime-default",
              let entry = config().models[model] else {
            throw RuntimeError.message("model must name a declared ASR model")
        }
        // Fail with the native load error instead of committing an unusable
        // model/backend. Current sessions keep their original model handles.
        _ = try await worker.load(model: model, path: entry.path, backend: entry.backend)
        try await selection.select(model)
        return .json(["default_model": model])
    }

    private func load(_ request: HTTPRequest) async throws -> HTTPResponse {
        let body = try Self.body(request)
        guard let model = body["model"] as? String else {
            throw RuntimeError.message("field \"model\" is required")
        }
        guard let entry = config().models[model] else {
            throw RuntimeError.message("unknown model \(model); declared models: \(config().models.keys.sorted())")
        }
        let backend = body["backend"] as? String ?? entry.backend
        let result = try await worker.load(model: model, path: entry.path, backend: backend)
        return .json(["model": model, "result": result])
    }

    private func unload(_ request: HTTPRequest) async throws -> HTTPResponse {
        let body = try Self.body(request)
        guard let model = body["model"] as? String else {
            throw RuntimeError.message("field \"model\" is required")
        }
        // Optional resident models are unloadable by name even though they are
        // not declared in `models`; anything else must still fail explicitly.
        if model == EnhanceHost.modelName {
            return .json(["model": model, "result": try await enhance.unload()])
        }
        if model == "smart-turn" || model == "gigaam-multilingual-ctc" {
            do {
                return .json(["model": model, "result": try await worker.unload(model: model)])
            } catch let error as RuntimeError where error.description.contains("is not loaded") {
                // Nothing was resident: the documented idempotent answer.
                return .json(["model": model, "result": ["unloaded": model, "loaded": false]])
            }
        }
        guard config().models[model] != nil else {
            throw RuntimeError.message("unknown model \(model)")
        }
        return .json(["model": model, "result": try await worker.unload(model: model)])
    }

    // MARK: - One-shot

    private func transcribe(_ request: HTTPRequest) async throws -> HTTPResponse {
        let form = try transcriptionForm(request)
        let requested = request.query["model"] ?? form.fields["model"] ?? ((try? Self.body(request))?["model"] as? String)
        guard let requested else { throw RuntimeError.message("query parameter \"model\" is required") }
        let model = try await selection.resolve(requested)
        guard let entry = config().models[model] else {
            throw RuntimeError.message("unknown model \(model)")
        }
        // A WAV's own container metadata is authoritative, including when a client
        // also sends stale optional rate/channel fields. Multipart metadata applies
        // to raw PCM only; all paths use the same stateful-capable normalizer.
        let wavHasFormat = Audio.isWAV(form.audio)
        let multipartRate: Double?
        if !wavHasFormat, let value = form.fields["sample_rate"] {
            guard let parsed = Double(value), parsed.isFinite else {
                throw RuntimeError.message("sample_rate must be a number")
            }
            multipartRate = parsed
        } else { multipartRate = nil }
        let multipartChannels: UInt32?
        if !wavHasFormat, let value = form.fields["channel_count"] ?? form.fields["channels"] {
            guard let parsed = Int(value), (1...32).contains(parsed) else {
                throw RuntimeError.message("channel_count must be an integer from 1 to 32")
            }
            multipartChannels = UInt32(parsed)
        } else { multipartChannels = nil }
        let audio = try Audio.normalize(
            body: form.audio,
            rawFormat: request.headers["x-sample-format"],
            sampleRate: wavHasFormat ? nil : (multipartRate ?? (try inputSampleRate(request, body: nil))),
            channelCount: wavHasFormat ? nil : (multipartChannels ?? (try inputChannelCount(request, body: nil)))
        )
        guard !audio.samples.isEmpty else { throw RuntimeError.message("empty audio") }
        let priority = request.query["priority"] ?? form.fields["priority"] ?? "batch"
        let window = (request.query["window_ms"] ?? form.fields["window_ms"]).flatMap(Int.init)
        // Only batch transcriptions are split, so only they carry the limit;
        // interactive requests keep the single-job path.
        let batchChunkMs: Int? = priority == "batch" ? config().batchChunkMs : nil
        let started = Date()
        let result = try await worker.transcribeReady(
            pcm: audio.samples,
            model: model,
            entry: entry,
            language: request.query["language"] ?? form.fields["language"],
            windowMs: window,
            maxChunkMs: batchChunkMs,
            priority: priority
        )
        log("transcribe model=\(model) audio_ms=\(audio.samples.count * 1000 / 16_000) priority=\(priority)")
        var payload = result
        payload["wall_ms"] = Int(Date().timeIntervalSince(started) * 1000)
        payload["audio_ms"] = audio.samples.count * 1000 / 16_000
        return .json(payload)
    }

    /// OpenAI-compatible clients upload `file` and metadata as multipart form data;
    /// the original raw WAV/PCM request remains supported unchanged.
    private func transcriptionForm(_ request: HTTPRequest) throws -> (audio: Data, fields: [String: String], isMultipart: Bool) {
        guard let boundary = try MultipartFormData.boundary(from: request.headers["content-type"]) else {
            return (request.body, [:], false)
        }
        let parts = try MultipartFormData.parse(request.body, boundary: boundary)
        var fields: [String: String] = [:]
        var audio: Data?
        for part in parts {
            if part.name == "file" {
                guard audio == nil else { throw RuntimeError.message("multipart form contains more than one file field") }
                audio = part.data
            } else if part.filename == nil {
                guard let value = String(data: part.data, encoding: .utf8) else {
                    throw RuntimeError.message("multipart field \(part.name) must be UTF-8")
                }
                fields[part.name] = value
            }
        }
        guard let audio else { throw RuntimeError.message("multipart form is missing file") }
        return (audio, fields, true)
    }

    // MARK: - Explicit optional operations (never on the ASR path)

    /// Availability of operations backed by optional model assets, so a client
    /// reads the truth from the listing instead of discovering it by failure.
    /// `available` always comes from the files on disk, never a constant.
    private func audioFeatures() async -> HTTPResponse {
        let alignmentPath = alignmentToolchain().model
        let optional = (try? await worker.stats())?["optional_models"] as? [[String: Any]] ?? []
        func loaded(_ model: String) -> Bool {
            optional.first { $0["model"] as? String == model }?["loaded"] as? Bool ?? false
        }
        let turnModel = "smart-turn"
        let alignmentModel = "gigaam-multilingual-ctc"
        let bundle = enhancementBundle()
        return .json([
            "turn_detection": [
                "available": FileManager.default.fileExists(atPath: Paths.smartTurnModel.path),
                "loaded": loaded(turnModel),
                "model": "smart-turn-v3.2",
                "window_ms": 8000,
            ] as [String: Any],
            "word_alignment": [
                "available": FileManager.default.fileExists(atPath: alignmentPath),
                "loaded": loaded(alignmentModel),
                "model": alignmentModel,
                "engine": "GigaAM Multilingual CTC",
                "backend": config().alignmentBackend,
                "resolution_ms": 40,
                "max_audio_ms": 25000,
                "languages": ["ru", "en", "kk", "ky", "uz"],
            ] as [String: Any],
            "enhancement": [
                "available": FileManager.default.isExecutableFile(atPath: enhance.binaryPath)
                    && EnhanceHost.isModelAvailable(bundle),
                "loaded": (await enhance.stats()["loaded"] as? Bool) ?? false,
                "model": EnhanceHost.modelName,
                "engine": EnhanceHost.engine,
                "sample_rate": 16000,
                "max_audio_ms": 600_000,
                "streaming": true,
            ] as [String: Any],
        ])
    }

    /// Smart Turn over the client's audio tail. The runtime owns the asset path:
    /// a client cannot point the worker at an arbitrary file.
    private func turn(_ request: HTTPRequest) async throws -> HTTPResponse {
        let model = request.query["model"] ?? "smart-turn"
        guard model == "smart-turn" else {
            throw RuntimeError.message("unknown turn model \(model); use smart-turn")
        }
        let path = Paths.smartTurnModel.path
        guard FileManager.default.fileExists(atPath: path) else {
            throw RuntimeError.message("smart-turn model is not installed; install the optional component")
        }
        let audio = try Audio.normalize(
            body: request.body,
            rawFormat: request.headers["x-sample-format"],
            sampleRate: try inputSampleRate(request, body: nil, audio: request.body),
            channelCount: try inputChannelCount(request, body: nil, audio: request.body)
        )
        guard !audio.samples.isEmpty else { throw RuntimeError.message("empty audio") }
        let started = Date()
        var payload = try await worker.turn(pcm: audio.samples, model: model, path: path)
        payload["wall_ms"] = Int(Date().timeIntervalSince(started) * 1000)
        log("turn audio_ms=\(audio.samples.count * 1000 / 16_000) complete=\(payload["is_turn_complete"] ?? "?")")
        return .json(payload)
    }

    // MARK: - Forced alignment (explicit optional operation, never on the ASR path)

    /// Resolves the forced-alignment model and backend: an explicit `alignment`
    /// config wins, otherwise the managed optional component.
    private func alignmentToolchain() -> (model: String, backend: String) {
        let settings = config()
        let model = settings.alignmentModel.isEmpty ? Paths.alignmentModel.path : settings.alignmentModel
        return (model, settings.alignmentBackend)
    }

    /// Word timestamps for an existing transcript over the client's audio. Every
    /// guard runs before any worker IPC, so a bad request never reaches the model.
    private func align(_ request: HTTPRequest) async throws -> HTTPResponse {
        let body = try Self.body(request, limit: Self.alignBodyBytes)
        let model = body["model"] as? String ?? "gigaam-multilingual-ctc"
        guard model == "gigaam-multilingual-ctc" else {
            throw RuntimeError.message("unknown alignment model \(model); use gigaam-multilingual-ctc")
        }
        let text = (body["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else { throw RuntimeError.message("field \"text\" is required") }
        guard text.count <= 4000 else {
            throw RuntimeError.message("text is longer than 4000 characters")
        }
        let toolchain = alignmentToolchain()
        guard ["auto", "cpu", "gpu", "ane"].contains(toolchain.backend) else {
            throw RuntimeError.message("alignment.backend must be auto, cpu, gpu or ane")
        }
        let audioBytes = try audioData(request, body: body, field: "audio_base64")
        let audio = try Audio.normalize(
            body: audioBytes,
            rawFormat: body["sample_format"] as? String,
            sampleRate: try inputSampleRate(request, body: body, audio: audioBytes),
            channelCount: try inputChannelCount(request, body: body, audio: audioBytes)
        )
        guard !audio.samples.isEmpty else { throw RuntimeError.message("empty audio") }
        let audioMs = audio.samples.count * 1000 / 16_000
        guard audioMs <= 25_000 else {
            throw RuntimeError.message("audio is \(audioMs) ms; word alignment takes at most 25000 ms")
        }
        guard FileManager.default.fileExists(atPath: toolchain.model) else {
            throw RuntimeError.message("alignment model is not installed; install the optional component")
        }
        let started = Date()
        var payload = try await worker.align(
            pcm: audio.samples, text: text, model: model, path: toolchain.model, backend: toolchain.backend)
        payload["wall_ms"] = Int(Date().timeIntervalSince(started) * 1000)
        payload["resolution_ms"] = 40
        log("align words=\((payload["words"] as? [[String: Any]])?.count ?? 0) audio_ms=\(audioMs) wall_ms=\(payload["wall_ms"] ?? 0)")
        return .json(payload)
    }

    // MARK: - Speech enhancement (explicit optional operation, never on the ASR path)

    /// Resolves the LocalVQE bundle: an explicit `enhancement.model` config wins,
    /// otherwise the managed optional component.
    private func enhancementBundle() -> URL {
        let configured = config().enhancementModel
        return configured.isEmpty
            ? Paths.localVqeModel
            : URL(fileURLWithPath: configured, isDirectory: true)
    }

    /// Availability guards shared by the one-shot and streaming enhancement
    /// routes, always before any IPC: the sidecar binary and the pinned bundle
    /// are optional components, so their absence is an explicit 400.
    private func guardEnhancementAvailable(_ bundle: URL) throws {
        guard FileManager.default.isExecutableFile(atPath: enhance.binaryPath) else {
            throw RuntimeError.message(
                "speech enhancement sidecar not found at \(enhance.binaryPath); reinstall the application or set enhancement.binary")
        }
        guard EnhanceHost.isModelAvailable(bundle) else {
            throw RuntimeError.message("LocalVQE model is not installed; install the optional component")
        }
    }

    /// True when a JSON `Content-Type` selects the base64 fields inside the body;
    /// otherwise the raw body itself is the audio.
    private static func isJSONBody(_ request: HTTPRequest) -> Bool {
        request.headers["content-type"]?.lowercased().contains("json") ?? false
    }

    /// Decodes the audio field of the enhancement routes. Raw bodies pass through
    /// even when empty, so the shared decoder produces the usual "empty audio".
    private func audioData(_ request: HTTPRequest, body: [String: Any], field: String) throws -> Data {
        if Self.isJSONBody(request) {
            guard let encoded = body[field] as? String, let data = Data(base64Encoded: encoded) else {
                throw RuntimeError.message("field \"\(field)\" is required")
            }
            return data
        }
        return request.body
    }

    /// Optional counterpart: absent in a raw body, and a JSON `null` counts as absent.
    /// A present but undecodable field is an error, never a silent "no reference":
    /// dropping it would quietly turn echo cancellation into plain denoising.
    private func optionalAudioData(_ request: HTTPRequest, body: [String: Any], field: String) throws -> Data? {
        guard Self.isJSONBody(request) else { return nil }
        guard let value = body[field], !(value is NSNull) else { return nil }
        guard let encoded = value as? String, let data = Data(base64Encoded: encoded) else {
            throw RuntimeError.message("field \"\(field)\" is not valid base64")
        }
        return data
    }

    /// Sample format follows the audio form: a JSON `sample_format` field for the
    /// base64 form, the `X-Sample-Format` header for a raw body.
    private func sampleFormat(_ request: HTTPRequest, body: [String: Any]) -> String? {
        if Self.isJSONBody(request) {
            return body["sample_format"] as? String
        }
        return request.headers["x-sample-format"]
    }

    private func inputSampleRate(_ request: HTTPRequest, body: [String: Any]?, audio: Data? = nil) throws -> Double? {
        if let audio, Audio.isWAV(audio) { return nil }
        if let body, let value = body["sample_rate"] {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
                throw RuntimeError.message("sample_rate must be a number")
            }
            return number.doubleValue
        }
        guard let value = request.headers["x-sample-rate"] else { return nil }
        guard let rate = Double(value) else { throw RuntimeError.message("X-Sample-Rate must be a number") }
        return rate
    }

    private func inputChannelCount(_ request: HTTPRequest, body: [String: Any]?, audio: Data? = nil) throws -> UInt32? {
        if let audio, Audio.isWAV(audio) { return nil }
        if let body {
            if let value = body["channel_count"] ?? body["channels"] {
                guard let number = value as? NSNumber,
                      CFGetTypeID(number) != CFBooleanGetTypeID(),
                      number.doubleValue.isFinite,
                      number.doubleValue.rounded(.towardZero) == number.doubleValue,
                      number.doubleValue >= 1, number.doubleValue <= 32 else {
                    throw RuntimeError.message("channel_count must be an integer from 1 to 32")
                }
                return number.uint32Value
            }
        }
        guard let value = request.headers["x-channel-count"] else { return nil }
        guard let count = UInt32(value) else { throw RuntimeError.message("X-Channel-Count must be a positive integer") }
        return count
    }

    /// The sidecar requires matching lengths: a short reference is zero-padded, a
    /// long one truncated, so a client never has to.
    static func alignedReference(_ reference: [Float]?, to mic: [Float]) -> [Float]? {
        guard let reference else { return nil }
        if reference.count == mic.count { return reference }
        if reference.count > mic.count { return Array(reference.prefix(mic.count)) }
        return reference + [Float](repeating: 0, count: mic.count - reference.count)
    }

    private func enhance(_ request: HTTPRequest) async throws -> HTTPResponse {
        // A JSON Content-Type selects the base64 form; otherwise the raw body
        // *is* the audio and there is no JSON to parse.
        let body = Self.isJSONBody(request) ? try Self.body(request, limit: Self.enhanceBodyBytes) : [:]
        let model = body["model"] as? String ?? EnhanceHost.modelName
        guard model == EnhanceHost.modelName else {
            throw RuntimeError.message("unknown enhancement model \(model); use local-vqe")
        }
        let micBytes = try audioData(request, body: body, field: "mic_base64")
        let mic = try Audio.normalize(
            body: micBytes,
            rawFormat: sampleFormat(request, body: body),
            sampleRate: try inputSampleRate(request, body: body, audio: micBytes),
            channelCount: try inputChannelCount(request, body: body, audio: micBytes)
        )
        guard !mic.samples.isEmpty else { throw RuntimeError.message("empty audio") }
        let audioMs = mic.samples.count * 1000 / 16_000
        guard mic.samples.count <= EnhanceHost.maxOneShotSamples else {
            throw RuntimeError.message("audio is \(audioMs) ms; the limit is 600000 ms")
        }
        var reference: [Float]?
        if let referenceBytes = try optionalAudioData(request, body: body, field: "reference_base64") {
            let decoded = try Audio.normalize(
                body: referenceBytes,
                rawFormat: sampleFormat(request, body: body),
                sampleRate: try inputSampleRate(request, body: body, audio: referenceBytes),
                channelCount: try inputChannelCount(request, body: body, audio: referenceBytes)
            )
            reference = Self.alignedReference(decoded.samples, to: mic.samples)
        }
        let bundle = enhancementBundle()
        try guardEnhancementAvailable(bundle)
        let started = Date()
        let result = try await enhance.enhance(mic: mic.samples, reference: reference, bundle: bundle)
        let wav = Audio.wav16(samples: result.samples, sampleRate: 16_000)
        log("enhance audio_ms=\(audioMs) reference=\(reference != nil) inference_ms=\(result.inferenceMs)")
        return .json([
            "model": model,
            "engine": EnhanceHost.engine,
            "audio_base64": wav.base64EncodedString(),
            "sample_rate": 16000,
            "sample_format": "wav",
            "audio_ms": audioMs,
            "inference_ms": result.inferenceMs,
            "wall_ms": Int(Date().timeIntervalSince(started) * 1000),
            "echo_cancellation": reference != nil,
        ])
    }

    private func enhanceStreamOpen(_ request: HTTPRequest) async throws -> HTTPResponse {
        let body = try Self.body(request)
        let model = body["model"] as? String ?? EnhanceHost.modelName
        guard model == EnhanceHost.modelName else {
            throw RuntimeError.message("unknown enhancement model \(model); use local-vqe")
        }
        let bundle = enhancementBundle()
        try guardEnhancementAvailable(bundle)
        let id = try await enhance.streamOpen(bundle: bundle)
        return .json(["stream": id, "model": model])
    }

    private func enhanceStreamAudio(_ request: HTTPRequest) async throws -> HTTPResponse {
        let id = try streamID(request)
        let body = Self.isJSONBody(request) ? try Self.body(request, limit: Self.enhanceBodyBytes) : [:]
        let micBytes = try audioData(request, body: body, field: "mic_base64")
        // Keep source PCM intact until the host can apply the stream-scoped
        // normalizer; converting each HTTP push independently resets resampler
        // phase and drops delayed output between chunks.
        let mic = try Audio.decodeBuffer(
            body: micBytes,
            rawFormat: sampleFormat(request, body: body),
            sampleRate: try inputSampleRate(request, body: body, audio: micBytes),
            channelCount: try inputChannelCount(request, body: body, audio: micBytes)
        )
        guard mic.frameLength > 0 else { throw RuntimeError.message("empty audio") }
        let micFrames = Int(mic.frameLength)
        let audioMs = Int(Double(micFrames) * 1000 / mic.format.sampleRate)
        guard Double(micFrames) * Audio.sampleRate / mic.format.sampleRate <= Double(EnhanceHost.maxPushSamples) else {
            throw RuntimeError.message("audio is \(audioMs) ms; the limit is 60000 ms")
        }
        var reference: AVAudioPCMBuffer?
        if let referenceBytes = try optionalAudioData(request, body: body, field: "reference_base64") {
            let decoded = try Audio.decodeBuffer(
                body: referenceBytes,
                rawFormat: sampleFormat(request, body: body),
                sampleRate: try inputSampleRate(request, body: body, audio: referenceBytes),
                channelCount: try inputChannelCount(request, body: body, audio: referenceBytes)
            )
            guard decoded.frameLength > 0 else { throw RuntimeError.message("empty reference audio") }
            guard Double(decoded.frameLength) * Audio.sampleRate / decoded.format.sampleRate <= Double(EnhanceHost.maxPushSamples) else {
                let referenceMs = Int(Double(decoded.frameLength) * 1000 / decoded.format.sampleRate)
                throw RuntimeError.message("reference audio is \(referenceMs) ms; the limit is 60000 ms")
            }
            reference = decoded
        }
        let result = try await enhance.streamAudio(id: id, mic: mic, reference: reference)
        return .json([
            "stream": id,
            "samples_base64": Audio.encodeF32LE(result.samples),
            "sample_format": "f32le",
            "samples": result.samples.count,
            "audio_ms": audioMs,
            "inference_ms": result.inferenceMs,
        ])
    }

    private func enhanceStreamEnd(_ request: HTTPRequest) async throws -> HTTPResponse {
        let id = try streamID(request)
        let samples = try await enhance.streamEnd(id: id)
        return .json([
            "stream": id,
            "samples_base64": Audio.encodeF32LE(samples),
            "sample_format": "f32le",
            "samples": samples.count,
            "ended": true,
        ])
    }

    private func enhanceStreamCancel(_ request: HTTPRequest) async throws -> HTTPResponse {
        let id = try streamID(request)
        await enhance.streamCancel(id: id)
        return .json(["stream": id, "cancelled": true])
    }

    // MARK: - Post-transcription diarization (never on the ASR/streaming path)

    /// Resolves the Wavo 0.6 CLI and model for post-transcription Nemotron.
    /// `env` wins, then an explicit `diarization.binary`/`model`, then the managed
    /// optional components. Returns the lock URL whenever a managed path is in play,
    /// so publish/remove/invocation serialize on one flock file.
    private func diarizationToolchain() -> (binary: String, model: String, backend: String, lockURL: URL?) {
        let settings = config()
        let envBinary = ProcessInfo.processInfo.environment["SPEECH_RUNTIME_WAVO_BINARY"]
        let managedBinary = Paths.diarizationBinaryPath.path
        let binary = envBinary
            ?? (settings.diarizationBinary.isEmpty ? managedBinary : settings.diarizationBinary)
        let model = settings.diarizationModel.isEmpty ? Paths.diarizationModelPath.path : settings.diarizationModel
        let usesManaged = binary == managedBinary || model == Paths.diarizationModelPath.path
        return (binary, model, settings.diarizationBackend, usesManaged ? Paths.diarizationLock : nil)
    }

    private func diarizationCapabilities() -> HTTPResponse {
        let toolchain = diarizationToolchain()
        return .json([
            "post_transcription_only": true,
            "modes": [
                "source": ["available": true],
                "nemotron": [
                    "available": DiarizationHost.isExecutable(toolchain.binary),
                    "model": "nemotron-diarization",
                    "model_available": DiarizationHost.isModelAvailable(toolchain.model),
                    "engine": "wavo 0.6",
                    "backend": toolchain.backend,
                ] as [String: Any],
            ] as [String: Any],
        ])
    }

    private func diarize(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard request.body.count <= Self.diarizationBodyBytes else {
            throw RuntimeError.message(
                "diarization request body is \(request.body.count) bytes; the limit is \(Self.diarizationBodyBytes)")
        }
        let body = try Self.body(request)
        guard let name = body["mode"] as? String,
              let mode = Diarization.Mode(rawValue: name) else {
            throw RuntimeError.message("mode must be source or nemotron")
        }
        guard let segments = body["segments"] as? [[String: Any]] else {
            throw RuntimeError.message("segments must be an array")
        }
        let offset: Int
        if let rawOffset = body["system_audio_offset_ms"] {
            guard CFGetTypeID(rawOffset as AnyObject) != CFBooleanGetTypeID(),
                  let value = rawOffset as? Int else {
                throw RuntimeError.message("system_audio_offset_ms must be an integer")
            }
            offset = value
        } else {
            offset = 0
        }
        // Validate every segment (and the offset) before any costly model load.
        // `annotate` never redecodes or reorders transcript content.
        let bySource = try Diarization.annotate(
            segments, mode: .source, systemAudioOffsetMs: offset
        )
        var turns: [Diarization.Turn] = []
        if mode == .nemotron && segments.contains(where: { $0["source"] as? String == "system" }) {
            guard let encoded = body["system_audio_base64"] as? String,
                  let wav = Data(base64Encoded: encoded),
                  wav.count >= 44,
                  wav.prefix(4) == Data("RIFF".utf8),
                  wav[8..<12] == Data("WAVE".utf8) else {
                throw RuntimeError.message("nemotron requires system_audio_base64 containing a WAV file")
            }
            let toolchain = diarizationToolchain()
            turns = try await diarization.diarize(
                wav: wav, binary: toolchain.binary, model: toolchain.model,
                backend: toolchain.backend, lock: toolchain.lockURL
            )
        }
        let annotated = mode == .source ? bySource : try Diarization.annotate(
            segments, mode: .nemotron, turns: turns, systemAudioOffsetMs: offset
        )
        log("diarization mode=\(mode.rawValue) segments=\(segments.count) turns=\(turns.count)")
        return .json([
            "mode": mode.rawValue,
            "segments": annotated,
            "turns": turns.map { turn in
                Diarization.Turn(speaker: turn.speaker, startMs: turn.startMs + offset,
                                 endMs: turn.endMs + offset).json
            },
        ])
    }

    // MARK: - TTS

    private func ttsEntry(_ body: [String: Any]) throws -> (String, TtsModelEntry) {
        guard let model = body["model"] as? String else {
            throw RuntimeError.message("field \"model\" is required")
        }
        guard let entry = config().ttsModels[model] else {
            throw RuntimeError.message(
                "unknown TTS model \(model); declared models: \(config().ttsModels.keys.sorted())")
        }
        return (model, entry)
    }

    private func ttsModels() async throws -> HTTPResponse {
        var rows: [[String: Any]] = []
        let loaded = await tts.loaded
        for (name, entry) in config().ttsModels.sorted(by: { $0.key < $1.key }) {
            var row: [String: Any] = [
                "model": name,
                "engine": entry.engine,
                "modelId": entry.modelId,
                "displayName": entry.displayName ?? name,
                "sampleRate": entry.sampleRate,
                "variants": entry.variants,
                "requiresReferenceAudio": true,
                "loaded": loaded.modelId == entry.modelId,
                "loadedVariant": NSNull(),
                "memory": await tts.memoryReport ?? NSNull(),
            ]
            if loaded.modelId == entry.modelId, let variant = await tts.residentVariant {
                row["loadedVariant"] = variant
            }
            if let info = try? await tts.info(model: name, entry: entry) {
                row["artifact"] = info
                row["exists"] = info["exists"] ?? false
                row["bytes"] = info["bytes"] ?? 0
            }
            rows.append(row)
        }
        return .json([
            "models": rows,
            "pid": await tts.pid ?? -1,
            "loadedModel": loaded.modelId ?? NSNull(),
            "loadedVariant": await tts.residentVariant ?? NSNull(),
            "restarts": await tts.restartCount,
        ])
    }

    private func ttsLoad(_ request: HTTPRequest) async throws -> HTTPResponse {
        let (model, entry) = try ttsEntry(try Self.body(request))
        let variant = (try? Self.body(request))?["variant"] as? String
        let result = try await tts.load(model: model, entry: entry, variant: variant)
        log("tts load model=\(model) engine=\(entry.engine)")
        return .json(["model": model, "result": result])
    }

    private func ttsUnload(_ request: HTTPRequest) async throws -> HTTPResponse {
        let (model, _) = try ttsEntry(try Self.body(request))
        let result = try await tts.unload(model: model)
        log("tts unload model=\(model)")
        return .json(["model": model, "result": result])
    }

    private func ttsRegisterVoice(_ request: HTTPRequest) async throws -> HTTPResponse {
        let body = try Self.body(request)
        guard let name = body["name"] as? String,
              let referenceText = body["referenceText"] as? String,
              let encoded = body["audioBase64"] as? String,
              let wav = Data(base64Encoded: encoded)
        else {
            throw RuntimeError.message("name, referenceText and audioBase64 are required")
        }
        let voice = try await voices.register(
            name: name,
            language: body["language"] as? String,
            referenceText: referenceText,
            wav: wav)
        log("tts voice registered name=\(name)")
        return .json(["voice": voice])
    }

    private func ttsDeleteVoice(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard let id = request.query["id"], !id.isEmpty else {
            throw RuntimeError.message("query parameter \"id\" is required")
        }
        return .json(["id": id, "deleted": try await voices.delete(id)])
    }

    private func ttsSynthesize(_ request: HTTPRequest) async throws -> HTTPResponse {
        let body = try Self.body(request)
        let (model, entry) = try ttsEntry(body)
        guard let text = body["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RuntimeError.message("field \"text\" is required")
        }
        var audioPath = body["referenceAudioPath"] as? String
        var referenceText = body["referenceText"] as? String
        // True only for the temp WAV this request itself wrote: caller-supplied
        // `referenceAudioPath` (and voice profiles) are never deleted.
        var ownsTempAudio = false
        if let voiceId = body["voiceId"] as? String, !voiceId.isEmpty {
            guard let voice = await voices.get(voiceId) else {
                throw RuntimeError.message("unknown voice \(voiceId)")
            }
            audioPath = voice.audioPath
            referenceText = voice.referenceText
        } else if let encoded = body["referenceAudioBase64"] as? String,
                  let wav = Data(base64Encoded: encoded)
        {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("runtime-tts-\(UUID().uuidString).wav")
            try wav.write(to: url)
            audioPath = url.path
            ownsTempAudio = true
        }
        defer {
            if ownsTempAudio, let audioPath {
                try? FileManager.default.removeItem(atPath: audioPath)
            }
        }
        let started = Date()
        let result = try await tts.synthesize(
            model: model,
            entry: entry,
            text: text,
            language: body["language"] as? String,
            seed: (body["seed"] as? NSNumber)?.uint64Value,
            referenceAudioPath: audioPath,
            referenceText: referenceText,
            requestId: body["requestId"] as? String,
            variant: body["variant"] as? String)
        var payload = result
        payload["wallMs"] = Int(Date().timeIntervalSince(started) * 1000)
        log("tts synthesize model=\(model) chars=\(text.count)")
        return .json(payload)
    }

    private func ttsCancel(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard let requestId = (try Self.body(request))["requestId"] as? String else {
            throw RuntimeError.message("field \"requestId\" is required")
        }
        let count = await tts.cancel(requestId: requestId)
        return .json(["requestId": requestId, "cancelled": count > 0, "pending": count])
    }

    // MARK: - Streaming

    private func openStream(_ request: HTTPRequest) async throws -> HTTPResponse {
        let body = try Self.body(request)
        guard let requested = body["model"] as? String else {
            throw RuntimeError.message("field \"model\" is required")
        }
        let model = try await selection.resolve(requested)
        guard let entry = self.config().models[model] else {
            throw RuntimeError.message("unknown model \(model)")
        }
        var config: [String: Any] = [:]
        for (key, value) in (body["config"] as? [String: Any]) ?? [:] { config[key] = value }
        if let language = body["language"] as? String { config["language"] = language }
        // Client channel tag ("system"/"mic"): stored once at open, echoed by the
        // worker in every final/cancelled/error event of this session.
        if let source = body["source"] as? String { config["source"] = source }
        let id = UUID().uuidString
        let (result, generation) = try await worker.openReadySession(id: id, model: model, entry: entry, config: config)
        await sessions.insert(id, model: model, config: config, generation: generation)
        await idle.streamOpened(id, model: model, generation: generation)
        return .json(["stream": id, "model": model, "result": result])
    }

    private func streamAudio(_ request: HTTPRequest) async throws -> HTTPResponse {
        let id = try streamID(request)
        try await guardGeneration(id)
        let input = try Audio.decodeBuffer(
            body: request.body,
            rawFormat: request.headers["x-sample-format"],
            sampleRate: try inputSampleRate(request, body: nil, audio: request.body),
            channelCount: try inputChannelCount(request, body: nil, audio: request.body)
        )
        guard input.frameLength > 0 else { throw RuntimeError.message("empty audio") }
        try await sessions.acquireAudio(id)
        do {
            let samples = try await sessions.normalize(id, input: input)
            do {
                if !samples.isEmpty { try await worker.sessionAudio(id: id, pcm: samples) }
            } catch {
                // Converter state has advanced. Retiring the session makes the failed
                // input non-retryable rather than silently processing a shifted stream.
                await sessions.markEnded(id)
                try? await worker.cancelSession(id: id)
                await idle.streamClosed(id)
                throw error
            }
            let total = await sessions.addedSamples(id, count: samples.count)
            await worker.cleanup()
            await sessions.releaseAudio(id)
            return .json(["stream": id, "samples": total, "audio_ms": total * 1000 / 16_000])
        } catch {
            await sessions.releaseAudio(id)
            throw error
        }
    }

    private func endStream(_ request: HTTPRequest) async throws -> HTTPResponse {
        let id = try streamID(request)
        try await guardGeneration(id)
        try await sessions.acquireAudio(id)
        do {
            let tail = try await sessions.finishAudio(id)
            if !tail.isEmpty {
                try await worker.sessionAudio(id: id, pcm: tail)
                _ = await sessions.addedSamples(id, count: tail.count)
            }
            let result = try await worker.endSessionAndWait(id: id)
            await sessions.markEnded(id)
            await idle.streamClosed(id)
            await worker.cleanup()
            await sessions.releaseAudio(id)
            return .json(["stream": id, "ended": true, "result": result])
        } catch {
            // A failed end must still release the stream slot; otherwise a dead worker keeps
            // its model "in use" forever and idle unload can never run.
            await sessions.markEnded(id)
            await idle.streamClosed(id)
            await sessions.releaseAudio(id)
            throw error
        }
    }

    private func cancelStream(_ request: HTTPRequest) async throws -> HTTPResponse {
        let id = try streamID(request)
        try await guardGeneration(id)
        try await sessions.acquireAudio(id)
        do {
            try await worker.cancelSession(id: id)
        } catch {
            // The worker may have restarted; the session is dead either way.
        }
        await worker.forgetSession(id)
        await sessions.remove(id)
        await idle.streamClosed(id)
        await sessions.releaseAudio(id)
        return .json(["stream": id, "cancelled": true])
    }

    private func streamEvents(_ request: HTTPRequest) async throws -> HTTPResponse {
        let id = try streamID(request)
        let since = Int(request.query["since"] ?? "0") ?? 0
        let timeout = min(Double(request.query["wait"] ?? "0") ?? 0, 25)
        let (events, next) = await worker.pollEvents(session: id, since: since, timeout: timeout)
        let ended = await sessions.isEnded(id) || (events.contains { $0.name == "ended" })
        if ended {
            await sessions.markEnded(id)
            await idle.streamClosed(id)
        }
        for reaped in await sessions.sweep(now: Date()) { await idle.streamClosed(reaped) }
        await worker.cleanup()
        return .json([
            "stream": id,
            "next": next,
            "ended": ended,
            "events": events.map { ["event": $0.name, "data": $0.data] },
        ])
    }

    private func guardGeneration(_ id: String) async throws {
        let sessionGeneration = await sessions.generation(of: id)
        let workerGeneration = await worker.generation
        guard sessionGeneration == workerGeneration else {
            throw RuntimeError.message("worker restarted; reopen stream")
        }
    }

    private func streamID(_ request: HTTPRequest) throws -> String {
        if let id = request.query["stream"] { return id }
        if let id = (try? Self.body(request))?["stream"] as? String { return id }
        throw RuntimeError.message("query parameter \"stream\" is required")
    }

    static func body(_ request: HTTPRequest) throws -> [String: Any] {
        try body(request, limit: HTTPServer.Limits.bodyBytes)
    }

    /// Parses the JSON object body, refusing payloads past the route's cap with
    /// the same wording the diarization route uses.
    static func body(_ request: HTTPRequest, limit: Int) throws -> [String: Any] {
        guard request.body.count <= limit else {
            throw RuntimeError.message("request body is \(request.body.count) bytes; the limit is \(limit)")
        }
        guard !request.body.isEmpty else { return [:] }
        guard let object = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else {
            throw RuntimeError.message("request body must be a JSON object")
        }
        return object
    }
}

actor SessionTable {
    private enum AudioWaiterResult {
        case acquired
        case cancelled
    }

    private struct AudioWaiter {
        var id: UUID
        var continuation: CheckedContinuation<AudioWaiterResult, Never>
    }

    private struct Entry {
        var model: String
        var samples: Int
        var ended: Bool
        var endedAt: Date?
        /// Worker generation the session was opened against; mismatch means the worker died.
        var generation: Int
        /// Converter state belongs to this stream only and is released when it ends.
        var audioNormalizer: AudioNormalizer?
        var audioBusy: Bool
        var audioWaiters: [AudioWaiter]
    }

    /// Ended/cancelled sessions live this much longer so late event polls can still read them.
    static let endedGrace: TimeInterval = 300
    static let maxQueuedAudioRequests = 8

    private var entries: [String: Entry] = [:]

    func insert(_ id: String, model: String, config: [String: Any], generation: Int) {
        entries[id] = Entry(model: model, samples: 0, ended: false, endedAt: nil, generation: generation,
                            audioNormalizer: nil, audioBusy: false, audioWaiters: [])
    }

    func generation(of id: String) -> Int? {
        entries[id]?.generation
    }

    func addedSamples(_ id: String, count: Int) -> Int {
        guard var entry = entries[id] else { return count }
        entry.samples += count
        entries[id] = entry
        return entry.samples
   }

    func normalize(_ id: String, input: AVAudioPCMBuffer) throws -> [Float] {
        guard var entry = entries[id], !entry.ended else { throw RuntimeError.message("stream is not active") }
        if entry.audioNormalizer == nil {
            entry.audioNormalizer = try AudioNormalizer(inputFormat: input.format)
        }
        let samples = try entry.audioNormalizer!.append(input)
        entries[id] = entry
        return samples
    }

    /// Serializes chunk conversion, worker submission, and end/cancel for one stream.
    /// Different stream ids remain independent.
    func acquireAudio(_ id: String) async throws {
        try Task.checkCancellation()
        guard var entry = entries[id], !entry.ended else { throw RuntimeError.message("stream is not active") }
        if !entry.audioBusy {
            entry.audioBusy = true
            entries[id] = entry
            if Task.isCancelled {
                releaseAudio(id)
                throw CancellationError()
            }
            return
        }
        guard entry.audioWaiters.count < Self.maxQueuedAudioRequests else {
            throw RuntimeError.message("too many concurrent audio pushes for stream; retry after the current push")
        }
        let waiterID = UUID()
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<AudioWaiterResult, Never>) in
                guard var current = entries[id], !current.ended else {
                    continuation.resume(returning: .cancelled)
                    return
                }
                current.audioWaiters.append(AudioWaiter(id: waiterID, continuation: continuation))
                entries[id] = current
            }
        } onCancel: {
            Task { await self.cancelAudioWaiter(id, waiterID: waiterID) }
        }
        guard case .acquired = result else {
            if Task.isCancelled { throw CancellationError() }
            throw RuntimeError.message("stream is not active")
        }
        if Task.isCancelled {
            releaseAudio(id)
            throw CancellationError()
        }
        guard let current = entries[id], !current.ended else {
            releaseAudio(id)
            throw RuntimeError.message("stream is not active")
        }
    }

    func releaseAudio(_ id: String) {
        guard var entry = entries[id], entry.audioBusy else { return }
        if entry.audioWaiters.isEmpty {
            entry.audioBusy = false
        } else {
            let next = entry.audioWaiters.removeFirst()
            entries[id] = entry
            next.continuation.resume(returning: .acquired)
            return
        }
        entries[id] = entry
    }

    private func cancelAudioWaiter(_ id: String, waiterID: UUID) {
        guard var entry = entries[id],
              let index = entry.audioWaiters.firstIndex(where: { $0.id == waiterID }) else { return }
        let waiter = entry.audioWaiters.remove(at: index)
        entries[id] = entry
        waiter.continuation.resume(returning: .cancelled)
    }

    func finishAudio(_ id: String) throws -> [Float] {
        guard var entry = entries[id], !entry.ended else { return [] }
        let tail = try entry.audioNormalizer?.finish() ?? []
        entry.audioNormalizer = nil
        entries[id] = entry
        return tail
    }

    func markEnded(_ id: String) {
        guard entries[id] != nil else { return }
        entries[id]!.ended = true
        entries[id]!.endedAt = Date()
        entries[id]!.audioNormalizer = nil
    }

    func isEnded(_ id: String) -> Bool {
        entries[id]?.ended ?? true
   }

    func remove(_ id: String) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        entry.audioWaiters.forEach { $0.continuation.resume(returning: .cancelled) }
    }

    func queuedAudioRequests(_ id: String) -> Int {
        entries[id]?.audioWaiters.count ?? 0
    }

    func count() -> Int {
        entries.count
    }

    func activeCount() -> Int {
        entries.values.filter { !$0.ended }.count
    }

    /// Drops ended sessions retained past the grace period so health counts and memory fall.
    /// Returns the removed ids so the caller can release their idle-policy slots.
    func sweep(now: Date = Date(), grace: TimeInterval = SessionTable.endedGrace) -> [String] {
        var removed: [String] = []
        var retained: [String: Entry] = [:]
        for (id, entry) in entries {
            guard entry.ended, let endedAt = entry.endedAt,
                  now.timeIntervalSince(endedAt) >= grace else {
                retained[id] = entry
                continue
            }
            removed.append(id)
            entry.audioWaiters.forEach { $0.continuation.resume(returning: .cancelled) }
        }
        entries = retained
        return removed
    }
}
