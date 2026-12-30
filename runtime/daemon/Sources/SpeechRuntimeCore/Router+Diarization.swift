import Foundation

extension Router {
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

    func diarizationCapabilities() -> HTTPResponse {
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

    /// Finder file path: PCM in the body, one Wavo process, turns only.
    /// Live dictation still sends JSON with `system_audio_base64`.
    private func diarizeRawAudio(_ request: HTTPRequest) async throws -> HTTPResponse {
        let format = request.headers["x-sample-format"]
        let rate = try inputSampleRate(request, body: nil) ?? Audio.sampleRate
        let channels = try inputChannelCount(request, body: nil) ?? 1
        let wav: Data
        let durationMs: Int
        if format == "s16le", abs(rate - Audio.sampleRate) < 0.5, channels == 1 {
            guard request.body.count % 2 == 0 else {
                throw RuntimeError.message("raw audio body is not aligned to a complete sample frame")
            }
            wav = Audio.wav16Container(pcmS16le: request.body, sampleRate: Int(Audio.sampleRate))
            durationMs = max(1, request.body.count / 32)
        } else {
            let audio = try Audio.normalize(
                body: request.body, rawFormat: format, sampleRate: rate, channelCount: channels)
            guard !audio.samples.isEmpty else { throw RuntimeError.message("empty audio") }
            wav = Audio.wav16(samples: audio.samples, sampleRate: Int(Audio.sampleRate))
            durationMs = Int(Double(audio.samples.count) / Audio.sampleRate * 1_000)
        }
        guard durationMs > 0 else { throw RuntimeError.message("empty audio") }
        let segments: [[String: Any]] = [
            ["source": "system", "start_ms": 0, "end_ms": durationMs, "text": ""],
        ]
        _ = try Diarization.annotate(segments, mode: .source, systemAudioOffsetMs: 0)
        let toolchain = diarizationToolchain()
        let turns = try await diarization.diarize(
            wav: wav, binary: toolchain.binary, model: toolchain.model,
            backend: toolchain.backend, lock: toolchain.lockURL
        )
        let annotated = try Diarization.annotate(
            segments, mode: .nemotron, turns: turns, systemAudioOffsetMs: 0)
        log("diarization mode=nemotron raw segments=\(segments.count) turns=\(turns.count)")
        return .json([
            "mode": "nemotron",
            "segments": annotated,
            "turns": turns.map(\.json),
        ])
    }

    func diarize(_ request: HTTPRequest) async throws -> HTTPResponse {
        try await refuseWhileDraining()
        guard request.body.count <= Self.diarizationBodyBytes else {
            throw RuntimeError.message(
                "diarization request body is \(request.body.count) bytes; the limit is \(Self.diarizationBodyBytes)")
        }
        if request.headers["x-sample-format"] != nil {
            return try await diarizeRawAudio(request)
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
}
