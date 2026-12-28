import Foundation
import AVFoundation
import SpeechRuntimeCore

/// `sr`: command line client of a running Speech Runtime. Uses only the public loopback API.
@main
struct CLI {
    static func main() async {
        var arguments = Array(CommandLine.arguments.dropFirst())
        guard let command = arguments.first else {
            usage()
            exit(2)
        }
        arguments.removeFirst()
        do {
            switch command {
            case "health": try await health()
            case "models": try await models()
            case "load": try await load(arguments)
            case "unload": try await unload(arguments)
            case "transcribe": try await transcribe(arguments)
            case "enhance": throw RuntimeError.message("speech enhancement was removed; sr enhance is no longer available")
            case "doctor": try await doctor(arguments)
            case "features": try await features()
            case "stream": try await stream(arguments)
            case "sessions": try await sessions()
            case "end": try await endStream(arguments)
            case "cancel": try await cancelStream(arguments)
            case "status": try await status()
            case "diagnostics": print(try PerformanceCLI.run(arguments))
            case "dictionary": print(try await DictionaryCLI.run(arguments))
            case "help", "--help", "-h": usage()
            default:
                FileHandle.standardError.write(Data("unknown command \(command)\n".utf8))
                usage()
                exit(2)
            }
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            FileHandle.standardError.write(Data("sr: \(message)\n".utf8))
            exit(1)
        }
    }

    static func usage() {
        print("""
        sr <command>

          health                         worker and stream state
          models                         configured models and what is loaded
          load <model> [--backend auto|gpu|ane]
          unload <model>
          transcribe <audio-file> --model <name> [--language ru] [--window-ms N] [--priority batch|interactive]
          doctor [--model ID] [--require CAPABILITY]
                                         check daemon, worker and declared model capabilities
          features                       availability of the optional audio features
          stream <file.wav> --model <name> [--realtime N] [--language ru] [--config k=v]... [--json]
                                         feed a file as a live stream; prints finals with latencies
          status                         one-line machine-readable state for scripts
          diagnostics <enable|disable|status|clear> [--directory path]
                                         control performance metrics and show the latest snapshot
          dictionary [--file path]       inspect and edit the local shared spelling dictionary
          sessions                       active stream ids
          end <stream>                   flush trailing audio and wait for the final
          cancel <stream>                drop the stream and its queued work
        """)
    }

    static func client() throws -> RuntimeClient {
        var client = try RuntimeClient.local()
        if let base = ProcessInfo.processInfo.environment["SPEECH_RUNTIME_URL"], let url = URL(string: base) {
            client.baseURL = url
        }
        // The token stays on disk by default; the env override exists for agents
        // and scripts that run against an isolated daemon with its own token file.
        if let token = ProcessInfo.processInfo.environment["SPEECH_RUNTIME_TOKEN"], !token.isEmpty {
            client.token = token
        }
        return client
    }

    static func option(_ name: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    static func printJSON(_ value: [String: Any]) {
        let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .withoutEscapingSlashes])
        print(String(data: data ?? Data(), encoding: .utf8) ?? "{}")
    }

    static func health() async throws {
        let result = try await client().health()
        let worker = result["worker"] as? [String: Any] ?? [:]
        let models = (worker["models"] as? [[String: Any]] ?? []).filter { ($0["loaded"] as? Bool) == true }
        print("runtime: ok, uptime \(result["uptime_s"] ?? 0) s, streams \(result["streams"] ?? 0)")
        print("worker: pid \(worker["pid"] ?? -1), restarts \(worker["restarts"] ?? 0)")
        if models.isEmpty {
            print("loaded models: none")
        } else {
            for model in models {
                print("loaded: \(model["model"] ?? "?") on \(model["device"] ?? "?")")
            }
        }
    }

    /// One stable line, exit code reflects health: for scripts, cron and agents.
    static func status() async throws {
        do {
            let result = try await client().health()
            let worker = result["worker"] as? [String: Any] ?? [:]
            let loaded = (worker["models"] as? [[String: Any]] ?? [])
                .filter { ($0["loaded"] as? Bool) == true }
                .compactMap { $0["model"] as? String }
                .sorted()
                .joined(separator: ",")
            print("ok streams=\(result["streams"] ?? 0) models=\(loaded.isEmpty ? "none" : loaded) uptime=\(result["uptime_s"] ?? 0)")
        } catch {
            print("down unreachable")
            exit(1)
        }
    }

    static func sessions() async throws {
        let result = try await client().health()
        let streams = result["streams"] as? Int ?? 0
        if streams == 0 { print("no active streams") }
        else { print("streams: \(streams) (ids are held by the clients that opened them)") }
    }

    static func endStream(_ arguments: [String]) async throws {
        guard let stream = arguments.first, !stream.hasPrefix("--") else {
            throw RuntimeError.message("usage: sr end <stream>")
        }
        let result = try await client().endStream(stream)
        let pending = result["pending"] as? Int
        print("ended \(stream)\(pending.map { ", pending \($0)" } ?? "")")
    }

    static func cancelStream(_ arguments: [String]) async throws {
        guard let stream = arguments.first, !stream.hasPrefix("--") else {
            throw RuntimeError.message("usage: sr cancel <stream>")
        }
        _ = try await client().cancelStream(stream)
        print("cancelled \(stream)")
    }

    static func models() async throws {
        let result = try await client().models()
        let rows = result["models"] as? [[String: Any]] ?? []
        for row in rows {
            let loaded = (row["loaded"] as? Bool) == true ? "loaded" : "idle"
            let device = row["device"] as? String ?? "-"
            print("\(row["model"] ?? "?")  \(loaded)  backend=\(row["backend"] ?? "auto")  device=\(device)")
            print("  \(row["path"] ?? "")")
        }
    }

    static func load(_ arguments: [String]) async throws {
        guard let model = arguments.first, !model.hasPrefix("--") else {
            throw RuntimeError.message("usage: sr load <model> [--backend auto|gpu|ane]")
        }
        let backend = option("--backend", in: arguments)
        let started = Date()
        let result = try await client().load(model: model, backend: backend)
        let inner = result["result"] as? [String: Any] ?? [:]
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        print("loaded \(model) on \(inner["device"] ?? "?") in \(ms) ms (worker load \(inner["load_ms"] ?? "?") ms)")
    }

    static func unload(_ arguments: [String]) async throws {
        guard let model = arguments.first, !model.hasPrefix("--") else {
            throw RuntimeError.message("usage: sr unload <model>")
        }
        _ = try await client().unload(model: model)
        print("unloaded \(model)")
    }

    static func transcribe(_ arguments: [String]) async throws {
        guard let path = arguments.first, !path.hasPrefix("--") else {
            throw RuntimeError.message("usage: sr transcribe <audio-file> --model <name>")
        }
        guard let model = option("--model", in: arguments) else {
            throw RuntimeError.message("--model is required")
        }
        let started = Date()
        let runtime = try client()
        var pending: [Float] = []
        var transcript: [String] = []
        var decodedFrames = 0
        var audioMs = 0
        var asrMs = 0
        let chunkFrames = 30 * Int(AudioNormalizer.outputSampleRate)
        struct ChunkResult: Sendable {
            let audioMs: Int
            let asrMs: Int
            let text: String
        }
        let language = option("--language", in: arguments)
        let windowMs = option("--window-ms", in: arguments).flatMap(Int.init)
        let priority = option("--priority", in: arguments) ?? "batch"
        var pipeline = FileTranscriptionPipeline<ChunkResult> { samples in
            let result = try await runtime.transcribe(
                wav: Audio.wav16(samples: samples, sampleRate: Int(AudioNormalizer.outputSampleRate)),
                model: model,
                language: language,
                windowMs: windowMs,
                priority: priority
            )
            return ChunkResult(audioMs: result["audio_ms"] as? Int ?? 0,
                               asrMs: result["asr_ms"] as? Int ?? 0,
                               text: result["text"] as? String ?? "")
        }
        func record(_ result: ChunkResult?) {
            guard let result else { return }
            audioMs += result.audioMs
            asrMs += result.asrMs
            if !result.text.isEmpty { transcript.append(result.text) }
        }
        func append(_ samples: [Float]) async throws {
            try Task.checkCancellation()
            decodedFrames += samples.count
            pending.append(contentsOf: samples)
            while pending.count >= chunkFrames {
                record(try await pipeline.submit(Array(pending.prefix(chunkFrames))))
                pending.removeFirst(chunkFrames)
            }
        }
        func finishPending() async throws {
            guard decodedFrames > 0 else { throw RuntimeError.message("audio file is empty") }
            if !pending.isEmpty { record(try await pipeline.submit(pending)) }
            record(try await pipeline.finish())
        }
        let helper = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("sr-media-decode")
        do {
            if let helper, FileManager.default.isExecutableFile(atPath: helper.path) {
                let process = Process()
                let output = Pipe()
                process.executableURL = helper
                process.arguments = ["-nostdin", "-v", "error", "-threads", "1", "-max_alloc", "16777216", "-i", path,
                                     "-map", "0:a:0", "-vn", "-sn", "-dn", "-ac", "1", "-ar", "16000", "-c:a", "pcm_f32le", "-f", "f32le", "pipe:1"]
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                process.standardInput = FileHandle.nullDevice
                try process.run()
                do {
                    var remainder = Data()
                    while let data = try output.fileHandleForReading.read(upToCount: 65_536), !data.isEmpty {
                        remainder.append(data)
                        let aligned = remainder.count - remainder.count % 4
                        let samples: [Float] = remainder.withUnsafeBytes { bytes in
                            stride(from: 0, to: aligned, by: 4).map {
                                Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0, as: UInt32.self)))
                            }
                        }
                        remainder.removeFirst(aligned)
                        try await append(samples)
                    }
                    process.waitUntilExit()
                    guard process.terminationStatus == 0, remainder.isEmpty else {
                        throw RuntimeError.message("could not decode the audio track; the file may be damaged or its codec unsupported")
                    }
                } catch {
                    try? output.fileHandleForReading.close()
                    if process.isRunning { process.terminate() }
                    process.waitUntilExit()
                    throw error
                }
            } else {
                // Standalone development builds do not bundle the optional helper.
                let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
                guard file.length > 0 else { throw RuntimeError.message("audio file is empty") }
                let normalizer = try AudioNormalizer(inputFormat: file.processingFormat)
                guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_384) else {
                    throw RuntimeError.message("could not allocate audio buffer")
                }
                while file.framePosition < file.length {
                    try file.read(into: buffer)
                    guard buffer.frameLength > 0 else { break }
                    try await append(normalizer.append(buffer))
                }
                try await append(normalizer.finish())
            }
            try await finishPending()
        } catch {
            await pipeline.cancel()
            throw error
        }
        let wall = Int(Date().timeIntervalSince(started) * 1000)
        print("audio \(audioMs) ms, asr \(asrMs) ms, wall \(wall) ms, rtf \(String(format: "%.3f", Double(asrMs) / Double(max(audioMs, 1))))")
        print(transcript.joined(separator: " "))
    }

    static func features() async throws {
        printJSON(try await client().features())
    }

    /// Feeds the file at `--realtime` speed (default 1.0) in 100 ms chunks, polling events between
    /// chunks. This is the same path a microphone client uses, so the printed latency is real.
    static func streamSpeed(_ arguments: [String]) throws -> Double {
        guard arguments.contains("--realtime") else { return 1 }
        guard let raw = option("--realtime", in: arguments), let speed = Double(raw), speed.isFinite, speed >= 1e-9 else {
            throw RuntimeError.message("--realtime must be a finite number of at least 1e-9")
        }
        return speed
    }

    /// Read-only diagnostic: no model load or audio is sent.
    static func doctor(_ arguments: [String]) async throws {
        let model = option("--model", in: arguments)
        let capability = option("--require", in: arguments)
        guard !arguments.contains("--model") || model != nil,
              !arguments.contains("--require") || capability != nil else {
            throw RuntimeError.message("doctor requires values for --model and --require")
        }
        guard capability == nil || model != nil else {
            throw RuntimeError.message("--require needs --model")
        }
        let health: [String: Any]
        let catalog: [String: Any]
        do {
            let runtime = try client()
            health = try await runtime.health()
            catalog = try await runtime.models()
        } catch { throw RuntimeError.message("doctor cannot reach or authenticate with the runtime") }
        let worker = health["worker"] as? [String: Any] ?? [:]
        guard (worker["pid"] as? Int ?? -1) > 0, worker["error"] == nil else {
            throw RuntimeError.message("doctor: worker is unavailable")
        }
        let rows = catalog["models"] as? [[String: Any]] ?? []
        let report = try doctorReport(rows: rows, model: model, capability: capability)
        printJSON(report)
    }

    static func doctorReport(rows: [[String: Any]], model: String?, capability: String?) throws -> [String: Any] {
        var report: [String: Any] = ["ok": true, "worker": "available", "model_checked": model != nil,
                                      "capability_checked": capability != nil, "model_count": rows.count]
        if let model {
            guard let row = rows.first(where: { ($0["model"] as? String) == model }) else {
                throw RuntimeError.message("doctor: requested model is not declared")
            }
            if let capability, (row["capabilities"] as? [String: Any])?[capability] as? Bool != true {
                throw RuntimeError.message("doctor: requested capability is not available")
            }
            report["model_state"] = (row["loaded"] as? Bool) == true ? "loaded" :
                ((row["loading"] as? Bool) == true ? "loading" : "declared")
        }
        return report
    }

    static func stream(_ arguments: [String]) async throws {
        guard let path = arguments.first, !path.hasPrefix("--") else {
            throw RuntimeError.message("usage: sr stream <file.wav> --model <name> [--realtime N]")
        }
        guard let model = option("--model", in: arguments) else {
            throw RuntimeError.message("--model is required")
        }
        let json = arguments.contains("--json")
        let speed = try streamSpeed(arguments)
        let overrides = configOverrides(in: arguments)
        let wav = try Data(contentsOf: URL(fileURLWithPath: path))
        let (samples, rate) = try LocalPCM.decodeWAV(wav)
        guard abs(rate - 16_000) < 1 else {
            throw RuntimeError.message("file is \(Int(rate)) Hz; convert to 16000 Hz mono first")
        }

        let client = try client()
        var config: [String: Any] = [:]
        if let language = option("--language", in: arguments) { config["language"] = language }
        for (key, value) in overrides { config[key] = value }
        let opened = try await client.openStream(model: model, config: config)
        guard let stream = opened["stream"] as? String else {
            throw RuntimeError.message("daemon did not return a stream id")
        }

        let chunk = 1600
        let started = Date()
        var nextCursor = 0
        var finals = 0
        var jsonLines: [String] = []
        /// Audio position (s) that the client has fed, paired with the wall clock at feed time.
        var fedAudio = 0.0
        var fedClock = Date()

        func wallClock(atAudio seconds: Double) -> Date {
            // Feeding is paced, so a position between checkpoints maps linearly onto the clock.
            let behind = max(fedAudio - seconds, 0)
            return fedClock.addingTimeInterval(-behind / speed)
        }

        /// Prints one final with its stage-separated latency. Pure arithmetic lives in
        /// `StreamLatency` so tests can pin it down.
        func report(_ data: [String: Any]) {
            finals += 1
            let lastVoice = Double(data["last_voice_ms"] as? Int ?? 0) / 1000
            let detected = Double(data["detected_ms"] as? Int ?? 0) / 1000
            let text = data["text"] as? String ?? ""
            let receipt = Date()
            let stages = StreamLatency.stages(
                fed: wallClock(atAudio: lastVoice),
                receipt: receipt,
                silenceAudioMs: max((detected - lastVoice) * 1000, 0),
                queueMs: data["queue_ms"] as? Int ?? 0,
                asrMs: data["asr_ms"] as? Int ?? 0,
                speed: speed
            )
            let at = receipt.timeIntervalSince(started)
            if json {
                jsonLines.append(
                    "{\"utterance\":\(data["utterance"] ?? 0),\"at_s\":\(String(format: "%.2f", at)),\"e2e_ms\":\(stages.e2eMs),\"silence_ms\":\(stages.silenceMs),\"queue_ms\":\(stages.queueMs),\"asr_ms\":\(stages.asrMs),\"delivery_ms\":\(stages.deliveryMs),\"delivery_raw_ms\":\(stages.rawDeliveryMs),\"text\":\(jsonString(text))}"
                )
            } else {
                print(String(
                    format: "#%d e2e %d ms (silence %d, queue %d, asr %d, delivery %d)",
                    data["utterance"] as? Int ?? finals, stages.e2eMs, stages.silenceMs, stages.queueMs, stages.asrMs, stages.deliveryMs
                ))
                print("   \(text)")
            }
        }

        func drain(wait: Double) async throws {
            let batch = try await client.events(stream: stream, since: nextCursor, wait: wait)
            nextCursor = batch["next"] as? Int ?? nextCursor
            for event in batch["events"] as? [[String: Any]] ?? [] {
                guard let name = event["event"] as? String else { continue }
                let data = event["data"] as? [String: Any] ?? [:]
                if name == "final" {
                    report(data)
                } else if name == "error" {
                    let message = data["message"] as? String ?? "error"
                    FileHandle.standardError.write(Data("stream error: \(message)\n".utf8))
                }
            }
        }

        var offset = 0
        while offset < samples.count {
            let end = min(offset + chunk, samples.count)
            _ = try await client.streamAudio(stream: stream, pcm: Array(samples[offset..<end]))
            offset = end
            fedAudio = Double(offset) / 16_000
            fedClock = Date()
            try await drain(wait: 0)
            // Pace the feed so the model sees roughly real time; polling stays responsive.
            let target = Double(offset) / 16_000 / speed
            let elapsed = Date().timeIntervalSince(started)
            var remaining = target - elapsed
            guard remaining.isFinite else { throw RuntimeError.message("--realtime is too small for this audio") }
            while remaining > 0 {
                try await Task.sleep(nanoseconds: UInt64(min(remaining, 60) * 1_000_000_000))
                remaining = target - Date().timeIntervalSince(started)
            }
        }
        _ = try await client.endStream(stream)
        // Drain until the daemon reports ended:true (bounded), even with zero mid-stream finals.
        let drainDeadline = Date().addingTimeInterval(120)
        while Date() < drainDeadline {
            try await drain(wait: 0.2)
            // drain() already advances the cursor; only the ended flag matters here.
            let status = try await client.events(stream: stream, since: nextCursor, wait: 0)
            if (status["ended"] as? Bool) == true { break }
        }
        // Best-effort cleanup: after a worker restart the daemon rejects the stale stream.
        _ = try? await client.cancelStream(stream)
        let wall = Date().timeIntervalSince(started)
        if json {
            print("[" + jsonLines.joined(separator: ",\n") + "]")
        }
        FileHandle.standardError.write(Data(String(
            format: "fed %.1f s of audio in %.1f s, %d utterance(s)\n",
            Double(samples.count) / 16_000, wall, finals
        ).utf8))
    }

    /// Collects repeatable `--config k=v` overrides into a JSON value map.
    static func configOverrides(in arguments: [String]) -> [String: Any] {
        var values: [String: Any] = [:]
        var index = 0
        while index < arguments.count - 1 {
            if arguments[index] == "--config" {
                let pair = arguments[index + 1]
                if let equals = pair.firstIndex(of: "=") {
                    let key = String(pair[..<equals])
                    let raw = String(pair[pair.index(after: equals)...])
                    values[key] = parseConfigValue(raw)
                }
                index += 2
            } else {
                index += 1
            }
        }
        return values
    }

    static func parseConfigValue(_ raw: String) -> Any {
        if raw == "true" { return true }
        if raw == "false" { return false }
        if let int = Int(raw) { return int }
        if let double = Double(raw) { return double }
        return raw
    }

    static func jsonString(_ text: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: [text])
        let encoded = String(data: data ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
        return String(encoded.dropFirst().dropLast())
    }
}
