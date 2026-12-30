import Foundation

extension Router {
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

    func ttsModels() async throws -> HTTPResponse {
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

    func ttsLoad(_ request: HTTPRequest) async throws -> HTTPResponse {
        try await refuseWhileDraining()
        let (model, entry) = try ttsEntry(try Self.body(request))
        let variant = (try? Self.body(request))?["variant"] as? String
        let result = try await tts.load(model: model, entry: entry, variant: variant)
        log("tts load model=\(model) engine=\(entry.engine)")
        return .json(["model": model, "result": result])
    }

    func ttsUnload(_ request: HTTPRequest) async throws -> HTTPResponse {
        let (model, _) = try ttsEntry(try Self.body(request))
        let result = try await tts.unload(model: model)
        log("tts unload model=\(model)")
        return .json(["model": model, "result": result])
    }

    func ttsRegisterVoice(_ request: HTTPRequest) async throws -> HTTPResponse {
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

    func ttsDeleteVoice(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard let id = request.query["id"], !id.isEmpty else {
            throw RuntimeError.message("query parameter \"id\" is required")
        }
        return .json(["id": id, "deleted": try await voices.delete(id)])
    }

    func ttsSynthesize(_ request: HTTPRequest) async throws -> HTTPResponse {
        try await refuseWhileDraining()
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

    func ttsCancel(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard let requestId = (try Self.body(request))["requestId"] as? String else {
            throw RuntimeError.message("field \"requestId\" is required")
        }
        let count = await tts.cancel(requestId: requestId)
        return .json(["requestId": requestId, "cancelled": count > 0, "pending": count])
    }
}
