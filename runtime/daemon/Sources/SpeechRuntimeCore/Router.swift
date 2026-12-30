import CryptoKit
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
    public let diarization = DiarizationHost()
    /// Maintenance drain window; see `DrainGate`.
    let drain = DrainGate()
    public let startedAt = Date()
    public let log: @Sendable (String) -> Void
    private let sessions = SessionTable()
    private let selection: ModelSelection
    let dictionaryStore: DictionaryStore
    let profiler: PerformanceProfiler?

    public init(
        token: AuthToken,
        worker: WorkerClient,
        config: @escaping @Sendable () -> RuntimeConfig,
        idle: IdlePolicy,
        tts: TtsHost = TtsHost(binaryPath: "", log: { _ in }),
        voices: VoiceStore = VoiceStore(),
        configURL: URL? = nil,
        dictionaryStore: DictionaryStore = DictionaryStore(),
        profiler: PerformanceProfiler? = nil,
        log: @escaping @Sendable (String) -> Void
    ) {
        self.token = token
        self.worker = worker
        self.config = config
        self.idle = idle
        self.tts = tts
        self.voices = voices
        self.selection = ModelSelection(model: config().defaultModel, configURL: configURL)
        self.dictionaryStore = dictionaryStore
        self.profiler = profiler
        self.log = log
    }

    public func handle(_ request: HTTPRequest) async -> HTTPResponse {
        let settings = config()
        let origin = request.headers["origin"]
        if request.method == "OPTIONS" {
            guard let origin, settings.corsAllowedOrigins.contains(origin),
                  let requestedMethod = request.headers["access-control-request-method"],
                  ["GET", "POST", "DELETE"].contains(requestedMethod.uppercased()) else {
                return .error("CORS origin is not allowed", status: 403)
            }
            let allowedHeaders: Set<String> = ["authorization", "content-type", "x-sample-format", "x-sample-rate", "x-channel-count"]
            let requestedHeaders = (request.headers["access-control-request-headers"] ?? "")
                .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            guard requestedHeaders.allSatisfy(allowedHeaders.contains) else {
                return .error("CORS request headers are not allowed", status: 403)
            }
            return cors(.json(["ok": true]), origin: origin, settings: settings, preflight: true)
        }
        let path = request.pathIsCanonical
            ? request.path
            : canonicalPath(method: request.method, path: request.path, settings: settings)
        var routed = HTTPRequest(method: request.method, path: path, query: request.query,
                                 headers: request.headers, body: request.body, pathIsCanonical: true,
                                 originalPath: request.originalPath)
        let profilePath = strippedBasePath(request.originalPath, method: request.method, settings: settings)
        let profileMapping = settings.protocolProfiles.values
            .compactMap { $0["\(request.method) \(profilePath)"] }.first
        if let profileMapping {
            guard token.matches(request.headers["authorization"]) || (settings.bindIsLoopback && path == "/health") else {
                return .error("missing or invalid bearer token", status: 401)
            }
            do { routed = try mappedRequest(routed, mapping: profileMapping) }
            catch let error as RuntimeError { return .error(error.description, status: 400) }
            catch { return .error("request field mapping failed", status: 400) }
        }
        var response = await dispatch(routed, settings: settings)
        if let profileMapping { response = mappedResponse(response, mapping: profileMapping) }
        return origin.map { cors(response, origin: $0, settings: settings, preflight: false) } ?? response
    }

    /// Canonical route used by HTTP framing before body limits, admission lanes
    /// and route timeouts are selected. Legacy unprefixed routes remain valid.
    public func canonicalPath(method: String, path: String) -> String {
        canonicalPath(method: method, path: path, settings: config())
    }

    private func canonicalPath(method: String, path rawPath: String, settings: RuntimeConfig) -> String {
        var path = rawPath
        if !settings.basePath.isEmpty,
           !RuntimeConfig.isCanonicalRoute(method: method, path: path),
           (path == settings.basePath || path.hasPrefix(settings.basePath + "/")) {
            path = String(path.dropFirst(settings.basePath.count))
            if path.isEmpty { path = "/" }
        }
        var visited = Set<String>()
        while let target = settings.routeAliases["\(method) \(path)"] {
            guard visited.insert(path).inserted else { return rawPath }
            path = target
        }
        if let mapping = settings.protocolProfiles.values.compactMap({ $0["\(method) \(path)"] }).first {
            path = mapping.target
        }
        return path
    }

    private func strippedBasePath(_ rawPath: String, method: String, settings: RuntimeConfig) -> String {
        var path = rawPath
        if !settings.basePath.isEmpty,
           !RuntimeConfig.isCanonicalRoute(method: method, path: path),
           (path == settings.basePath || path.hasPrefix(settings.basePath + "/")) {
            path = String(path.dropFirst(settings.basePath.count))
            if path.isEmpty { path = "/" }
        }
        return path
    }

    private func mappedRequest(_ request: HTTPRequest, mapping: APIProtocolRoute) throws -> HTTPRequest {
        var query = request.query
        for (external, canonical) in mapping.requestFields {
            if let value = query.removeValue(forKey: external) {
                guard query[canonical] == nil else { throw RuntimeError.message("conflicting mapped query fields") }
                query[canonical] = value
            }
        }
        var body = request.body
        if !mapping.requestFields.isEmpty, !body.isEmpty {
            guard request.headers["content-type"]?.lowercased().contains("json") == true,
                  var object = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
                throw RuntimeError.message("declared field mappings require a JSON request body")
            }
            for (external, canonical) in mapping.requestFields {
                if let value = object.removeValue(forKey: external) {
                    guard object[canonical] == nil else { throw RuntimeError.message("conflicting mapped JSON fields") }
                    object[canonical] = value
                }
            }
            body = try JSONSerialization.data(withJSONObject: object)
        }
        return HTTPRequest(method: request.method, path: request.path, query: query,
                           headers: request.headers, body: body, pathIsCanonical: true,
                           originalPath: request.originalPath)
    }

    private func mappedResponse(_ response: HTTPResponse, mapping: APIProtocolRoute) -> HTTPResponse {
        guard !mapping.responseFields.isEmpty, response.status / 100 == 2,
              var object = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any] else { return response }
        for (canonical, external) in mapping.responseFields {
            if let value = object.removeValue(forKey: canonical) { object[external] = value }
        }
        return HTTPResponse(status: response.status, headers: response.headers,
                            body: (try? JSONSerialization.data(withJSONObject: object,
                                                              options: [.withoutEscapingSlashes])) ?? response.body)
    }

    private func dispatch(_ request: HTTPRequest, settings: RuntimeConfig) async -> HTTPResponse {
        let loopback = settings.bindIsLoopback
        guard (loopback && request.path == "/health") || token.matches(request.headers["authorization"]) else {
            return .error("missing or invalid bearer token", status: 401)
        }
        let stage = PerformanceStage.route(method: request.method, path: request.path)
        let ticket = stage == nil ? nil : profiler?.begin()
        let response = await dispatchAuthorized(request)
        if let stage { profiler?.finish(ticket, stage: stage, succeeded: (200..<300).contains(response.status)) }
        return response
    }

    private func dispatchAuthorized(_ request: HTTPRequest) async -> HTTPResponse {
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
            case ("POST", "/v1/audio/enhance"), ("POST", "/v1/enhance/streams"),
                 ("POST", "/v1/enhance/streams/audio"), ("POST", "/v1/enhance/streams/end"),
                 ("DELETE", "/v1/enhance/streams"):
                return .error("LocalVQE speech enhancement was removed; this endpoint is no longer available", status: 410)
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
            case ("POST", "/v1/text/format"): return await formatText(request)
            case ("POST", "/v1/maintenance/drain"): return try await setDrain(request)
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

    private func cors(_ response: HTTPResponse, origin: String, settings: RuntimeConfig,
                      preflight: Bool) -> HTTPResponse {
        guard settings.corsAllowedOrigins.contains(origin) else { return response }
        var result = response
        result.headers["Access-Control-Allow-Origin"] = origin
        result.headers["Vary"] = "Origin"
        if preflight {
            result.headers["Access-Control-Allow-Methods"] = "GET, POST, DELETE, OPTIONS"
            result.headers["Access-Control-Allow-Headers"] = "Authorization, Content-Type, X-Sample-Format, X-Sample-Rate, X-Channel-Count, X-Stream-Sequence"
            result.headers["Access-Control-Max-Age"] = "600"
        }
        return result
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
        workerState["session_buffer_bytes"] = internals.sessionBufferBytes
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
        await sweepSessions()
        await worker.cleanup()
        let serverConfig = config()
        let endpointHost = serverConfig.bindAddress.contains(":") ? "[\(serverConfig.bindAddress)]" : serverConfig.bindAddress
        let loopback = serverConfig.bindIsLoopback
        return .json([
            "ok": true,
            "draining": await drain.isDraining(),
            "version": "0.1.0",
            "server": [
                "bind_address": serverConfig.bindAddress,
                "port": serverConfig.port,
                "base_path": serverConfig.basePath,
                "endpoint": "http://\(endpointHost):\(serverConfig.port)\(serverConfig.basePath)",
                "auth_required": true,
                "health_auth_required": !loopback,
                "auth_configured": !token.value.isEmpty,
                "cors_allowed_origins": serverConfig.corsAllowedOrigins,
            ] as [String: Any],
            "uptime_s": Int(Date().timeIntervalSince(startedAt)),
            "memory": MemoryReport.capture().json,
            "worker": workerState,
            "default_model": (await selection.model) as Any? ?? NSNull(),
            "streams": await sessions.activeCount(),
            "stream_table_entries": await sessions.count(),
            "stream_opening": await sessions.openingCount(),
            "stream_limit": SessionTable.maxOpenSessions,
            "stream_table_limit": SessionTable.maxEntries,
            "tts": (try? await tts.stats()) ?? ["loaded": false],
            "enhancement": ["available": false, "removed": true],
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
        } else if model == "tinyasr-en-ru-uk" {
            // Use the full-context pass per VAD utterance. The existing public
            // protocol carries start_ms only and does not expose partials.
            result["native_streaming"] = false
            result["interim_results"] = false
            result["word_timestamps"] = false
        }
        return result
    }

    /// Per-route cap for meeting diarization. Raw s16le at 16 kHz fits about
    /// two hours; JSON+base64 still wastes a third of this on encoding.
    static let diarizationBodyBytes = 256 * 1024 * 1024

    /// The body cap a route's `Content-Length` is checked against at parse time,
    /// before the body even arrives.
    static func bodyLimit(for method: String, path: String) -> Int {
        switch (method, path) {
        case ("POST", "/v1/text/normalize"):
            return 1_048_576
        case ("POST", "/v1/text/format"):
            return 4_194_304
        case ("POST", "/v1/audio/diarization"):
            return diarizationBodyBytes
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
        try await refuseWhileDraining()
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
        try await refuseWhileDraining()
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
        if model == "local-vqe" { return .error("LocalVQE model support was removed", status: 410) }
        if model == "smart-turn" {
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
        try await refuseWhileDraining()
        let form = try transcriptionForm(request)
        let (priority, window) = try ASRParameters.transcription(query: request.query, fields: form.fields)
        let openAIResponseFormat = form.isMultipart ? (form.fields["response_format"] ?? "json") : nil
        if let openAIResponseFormat, openAIResponseFormat != "json" {
            throw RuntimeError.message("OpenAI response_format \(openAIResponseFormat) is not supported; use json")
        }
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
        let conversion = profiler?.begin()
        let audio = try Audio.normalize(
            body: form.audio,
            rawFormat: request.headers["x-sample-format"],
            sampleRate: wavHasFormat ? nil : (multipartRate ?? (try inputSampleRate(request, body: nil))),
            channelCount: wavHasFormat ? nil : (multipartChannels ?? (try inputChannelCount(request, body: nil)))
        )
        profiler?.finish(conversion, stage: .audioConversion)
        guard !audio.samples.isEmpty else { throw RuntimeError.message("empty audio") }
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
        let formatRequested = try optionalBoolean(request.query["format"] ?? form.fields["format"], name: "format") ?? false
        if formatRequested {
            guard let rawText = payload["text"] as? String else {
                throw RuntimeError.message("transcription result did not contain text")
            }
            let options = try formattingOptions(query: request.query, fields: form.fields)
            let formatted = try await formattedTranscript(rawText: rawText, options: options)
            payload["raw_text"] = formatted.rawText
            payload["formatted_text"] = formatted.formattedText
            payload["formatting_segments"] = try Self.formattingJSON(formatted.segments)
            payload["formatting_warnings"] = formatted.warnings
        }
        if openAIResponseFormat != nil {
            // Keep the native response fields for existing clients. OpenAI clients
            // consume its required `text` member and ignore runtime extensions.
            return .json(payload)
        }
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
        let optional = (try? await worker.stats())?["optional_models"] as? [[String: Any]] ?? []
        func loaded(_ model: String) -> Bool {
            optional.first { $0["model"] as? String == model }?["loaded"] as? Bool ?? false
        }
        let turnModel = "smart-turn"
        return .json([
            "turn_detection": [
                "available": FileManager.default.fileExists(atPath: Paths.smartTurnModel.path),
                "loaded": loaded(turnModel),
                "model": "smart-turn-v3.2",
                "window_ms": 8000,
            ] as [String: Any],
        ])
    }

    /// Smart Turn over the client's audio tail. The runtime owns the asset path:
    /// a client cannot point the worker at an arbitrary file.
    private func turn(_ request: HTTPRequest) async throws -> HTTPResponse {
        try await refuseWhileDraining()
        let model = request.query["model"] ?? "smart-turn"
        guard model == "smart-turn" else {
            throw RuntimeError.message("unknown turn model \(model); use smart-turn")
        }
        let path = Paths.smartTurnModel.path
        guard FileManager.default.fileExists(atPath: path) else {
            throw RuntimeError.message("smart-turn model is not installed; install the optional component")
        }
        let conversion = profiler?.begin()
        let audio = try Audio.normalize(
            body: request.body,
            rawFormat: request.headers["x-sample-format"],
            sampleRate: try inputSampleRate(request, body: nil, audio: request.body),
            channelCount: try inputChannelCount(request, body: nil, audio: request.body)
        )
        profiler?.finish(conversion, stage: .audioConversion)
        guard !audio.samples.isEmpty else { throw RuntimeError.message("empty audio") }
        let started = Date()
        var payload = try await worker.turn(pcm: audio.samples, model: model, path: path)
        payload["wall_ms"] = Int(Date().timeIntervalSince(started) * 1000)
        log("turn audio_ms=\(audio.samples.count * 1000 / 16_000) complete=\(payload["is_turn_complete"] ?? "?")")
        return .json(payload)
    }

    func inputSampleRate(_ request: HTTPRequest, body: [String: Any]?, audio: Data? = nil) throws -> Double? {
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

    func inputChannelCount(_ request: HTTPRequest, body: [String: Any]?, audio: Data? = nil) throws -> UInt32? {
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


    // MARK: - Maintenance drain

    /// Arms or clears the maintenance drain window (`POST /v1/maintenance/drain`).
    /// Body: `{"draining": <bool>, "ttl_seconds": <int>}`; the TTL is clamped to
    /// 1...600 s (default 120) so an app bug cannot arm a window that never ends.
    /// While the window is active only work-creating routes answer 503; health,
    /// model listing and stateless text routes stay available.
    private func setDrain(_ request: HTTPRequest) async throws -> HTTPResponse {
        let body = try Self.body(request)
        guard let draining = try optionalBoolean(body["draining"], name: "draining") else {
            throw RuntimeError.message("field \"draining\" is required")
        }
        var ttl: Double?
        if let raw = body["ttl_seconds"] {
            guard let number = raw as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite else {
                throw RuntimeError.message("field \"ttl_seconds\" must be an integer")
            }
            ttl = number.doubleValue
        }
        let effective = await drain.set(draining, ttlSeconds: ttl)
        log("drain set=\(draining) ttl_s=\(ttl.map { "\($0)" } ?? "default") effective=\(effective)")
        return .json(["ok": true, "draining": effective])
    }

    /// The drain check on every work-creating request: one actor hop for the
    /// deadline read, nothing held across it. The rejection is the standard
    /// retryable 503 envelope with the drain `Retry-After` hint.
    func refuseWhileDraining() async throws {
        guard await drain.isDraining() else { return }
        throw ResourceLimitError(
            "runtime is draining for maintenance; retry when the drain window closes",
            status: 503, retryAfter: DrainGate.retryAfter)
    }

    // MARK: - Streaming

    private func openStream(_ request: HTTPRequest) async throws -> HTTPResponse {
        try await refuseWhileDraining()
        let body = try Self.body(request)
        guard let requested = body["model"] as? String else {
            throw RuntimeError.message("field \"model\" is required")
        }
        let model = try await selection.resolve(requested)
        guard let entry = self.config().models[model] else {
            throw RuntimeError.message("unknown model \(model)")
        }
        let config = try ASRParameters.stream(body)
        let id = UUID().uuidString
        let janitor = await sessions.sweep(now: Date())
        for expired in janitor.ended { await idle.streamClosed(expired) }
        for abandoned in janitor.abandoned { await reapAbandoned(abandoned) }
        try await sessions.reserveOpen()
        do {
            let (result, generation) = try await worker.openReadySession(id: id, model: model, entry: entry, config: config)
            await sessions.insert(id, model: model, config: config, generation: generation)
            await idle.streamOpened(id, model: model, generation: generation)
            await sessions.releaseOpen()
            return .json(["stream": id, "model": model, "result": result])
        } catch {
            await sessions.releaseOpen()
            throw error
        }
    }

    private func streamAudio(_ request: HTTPRequest) async throws -> HTTPResponse {
        let id = try streamID(request)
        await sessions.touch(id)
        try await guardGeneration(id)
        let sequence: Int?
        if let raw = request.headers["x-stream-sequence"] {
            guard let value = Int(raw), value >= 0 else { throw RuntimeError.message("invalid stream sequence") }
            sequence = value
        } else { sequence = nil }
        let input = try Audio.decodeBuffer(
            body: request.body,
            rawFormat: request.headers["x-sample-format"],
            sampleRate: try inputSampleRate(request, body: nil, audio: request.body),
            channelCount: try inputChannelCount(request, body: nil, audio: request.body)
        )
        guard input.frameLength > 0 else { throw RuntimeError.message("empty audio") }
        try await sessions.acquireAudio(id)
        do {
            let digest: Data
            if sequence != nil {
                var hasher = SHA256()
                hasher.update(data: request.body)
                for key in ["x-sample-format", "x-sample-rate", "x-channel-count"] {
                    hasher.update(data: Data(("\0" + (request.headers[key] ?? "")).utf8))
                }
                digest = Data(hasher.finalize())
            } else {
                digest = Data()
            }
            if let total = try await sessions.checkSequence(id, sequence: sequence, digest: digest) {
                await sessions.releaseAudio(id)
                return .json(["stream": id, "samples": total, "audio_ms": total * 1000 / 16_000, "ack": sequence!])
            }
            let conversion = profiler?.begin()
            let samples = try await sessions.normalize(id, input: input)
            profiler?.finish(conversion, stage: .audioConversion)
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
            await sessions.commitSequence(id, sequence: sequence, digest: digest)
            await worker.cleanup()
            await sessions.releaseAudio(id)
            var response: [String: Any] = ["stream": id, "samples": total, "audio_ms": total * 1000 / 16_000]
            if let sequence { response["ack"] = sequence }
            return .json(response)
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
        await sessions.touch(id)
        let (events, next, firstAvailable) = await worker.pollEventsDetailed(session: id, since: since, timeout: timeout)
        let ended = await sessions.isEnded(id) || (events.contains { $0.name == "ended" })
        if ended {
            await sessions.markEnded(id)
            await idle.streamClosed(id)
        }
        let janitor = await sessions.sweep(now: Date())
        for reaped in janitor.ended { await idle.streamClosed(reaped) }
        for abandoned in janitor.abandoned { await reapAbandoned(abandoned) }
        await worker.cleanup()
        return .json([
            "stream": id,
            "next": next,
            "first_available": firstAvailable,
            "missed_events": since < firstAvailable,
            "ended": ended,
            "events": events.map { ["event": $0.name, "data": $0.data] },
        ])
    }

    /// Reap abandoned sessions independently of incoming HTTP traffic.
    public func sweepSessions(now: Date = Date()) async {
        let janitor = await sessions.sweep(now: now)
        for id in janitor.ended { await idle.streamClosed(id) }
        for id in janitor.abandoned { await reapAbandoned(id) }
        await worker.cleanup()
    }

    /// Tears down a session abandoned by its client. Buffers are dropped first and the id
    /// retired so a late worker event cannot recreate them; the worker cancel runs detached
    /// so route and health latency never waits on a wedged child.
    private func reapAbandoned(_ id: String) async {
        await worker.forgetSession(id)
        Task { try? await worker.cancelSession(id: id) }
        await idle.streamClosed(id)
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
