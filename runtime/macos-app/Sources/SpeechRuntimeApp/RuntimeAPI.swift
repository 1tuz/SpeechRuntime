#if os(macOS)
import Foundation
import Darwin
import ProcessMetrics
import RuntimeUIModel
import SpeechRuntimeCore
import SpeechTextTools

actor RuntimeAPI {
    static let endpoint = URL(string: "http://127.0.0.1:8477")!
    typealias RequestSender = (URLRequest) async throws -> (Data, URLResponse)
    private let endpointOverride: URL?
    private let tokenURL: URL
    private let sendRequest: RequestSender
    private var activeEndpoint: URL

    init(endpoint: URL? = nil, tokenURL: URL = AppPaths.token, sender: RequestSender? = nil) {
        self.endpointOverride = endpoint
        self.tokenURL = tokenURL
        self.activeEndpoint = endpoint ?? Self.activeEndpointFromSnapshot() ?? Self.endpoint
        if let sender {
            sendRequest = sender
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 8
            config.timeoutIntervalForResource = 600
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.urlCache = nil
            let session = URLSession(configuration: config, delegate: RejectAllRedirects(), delegateQueue: nil)
            sendRequest = { request in try await session.data(for: request) }
        }
    }

    private var endpoint: URL { activeEndpoint }

    /// Activate settings only after the daemon has been started or restarted.
    /// Saving pending values never redirects requests to a listener that is not running.
    func activateConfiguredEndpoint() {
        guard endpointOverride == nil else { return }
        activeEndpoint = Self.activeEndpointFromSnapshot() ?? Self.configuredEndpoint()
    }

    private static func activeEndpointFromSnapshot() -> URL? {
        guard let data = try? Data(contentsOf: AppPaths.support.appendingPathComponent("active-server.json")),
              let active = try? JSONDecoder().decode(ActiveServerEndpoint.self, from: data),
              kill(active.processID, 0) == 0 else { return nil }
        return active.url
    }

    /// Resolve the current listener on every request so a settings change and
    /// daemon restart are picked up by the already running menu bar app.
    private static func configuredEndpoint() -> URL {
        guard let config = try? AppPaths.readConfiguration() else { return endpoint }
        let server = config["server"] as? [String: Any] ?? [:]
        let address = server["bindAddress"] as? String ?? "127.0.0.1"
        let port = (server["port"] as? NSNumber)?.intValue ?? (config["port"] as? NSNumber)?.intValue ?? 8477
        let basePath = server["basePath"] as? String ?? ""
        let cors = server["cors"] as? [String: Any] ?? [:]
        let origins = cors["allowedOrigins"] as? [String] ?? []
        let routes = server["routes"] as? [String: String] ?? [:]
        guard (try? RuntimeConfig.validateServerSettings(bindAddress: address, port: port,
                                                         basePath: basePath,
                                                         corsAllowedOrigins: origins,
                                                         routeAliases: routes)) != nil else {
            return endpoint
        }
        let host: String
        switch address.lowercased() {
        case "0.0.0.0", "*": host = "127.0.0.1"
        case "::": host = "[::1]"
        default: host = address.contains(":") && !address.hasPrefix("[") ? "[\(address)]" : address
        }
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = port
        components.path = basePath
        return components.url ?? endpoint
    }
    func health() async throws -> RuntimeSnapshot {
        try JSONDecoder().decode(RuntimeSnapshot.self, from: await send("/health"))
    }
    /// Arms or clears the maintenance drain. While the daemon is draining,
    /// session/batch/model-load routes answer 503 with `Retry-After`, so no
    /// external client can start new work between a health validation and the
    /// service stop performed before an update replaces the app bundle.
    /// `ttl_seconds` (contract: 1...600) bounds the flag if the clear is lost.
    func setDrain(_ draining: Bool, ttlSeconds: Int = 120) async throws {
        _ = try await send("/v1/maintenance/drain", body: ["draining": draining, "ttl_seconds": ttlSeconds])
    }
    /// `/health` plus the top-level drain flag from the same contract. The flag
    /// is parsed here so `RuntimeSnapshot` stays free of maintenance state;
    /// a daemon without the field reports `draining == false`.
    func healthStatus() async throws -> (snapshot: RuntimeSnapshot, draining: Bool) {
        let data = try await send("/health")
        let snapshot = try JSONDecoder().decode(RuntimeSnapshot.self, from: data)
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return (snapshot, (object?["draining"] as? Bool) ?? false)
    }
    func selectModel(_ model: String) async throws {
        _ = try await send("/v1/models/select", body: ["model": model], timeout: 180)
    }
    func unloadModel(_ model: String) async throws {
        _ = try await send("/v1/models/unload", body: ["model": model])
    }
    func loadModel(_ model: String, backend: String? = nil) async throws {
        var body: [String: Any] = ["model": model]
        if let backend { body["backend"] = backend }
        _ = try await send("/v1/models/load", body: body, timeout: 180)
    }
    func transcribeBatch(samples: [Float], model: String) async throws -> String {
        var components = URLComponents(url: endpoint.appendingPathComponent("v1/audio/transcriptions"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "model", value: model), URLQueryItem(name: "priority", value: "batch")]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        // WorkerClient allows up to 565 seconds for on-demand model load + ASR.
        request.timeoutInterval = 600
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue("f32le", forHTTPHeaderField: "X-Sample-Format")
        request.setValue("16000", forHTTPHeaderField: "X-Sample-Rate")
        request.setValue("1", forHTTPHeaderField: "X-Channel-Count")
        let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw AppFailure(L("error.token")) }
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.httpBody = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        for attempt in 0...FinderBatchRetryPolicy.maximumRetries {
            let (responseData, response) = try await sendRequest(request)
            guard let http = response as? HTTPURLResponse else { throw AppFailure(L("error.response")) }
            if (200..<300).contains(http.statusCode) {
                let object = try JSONSerialization.jsonObject(with: responseData) as? [String: Any]
                return object?["text"] as? String ?? ""
            }
            guard let delay = FinderBatchRetryPolicy.delay(statusCode: http.statusCode,
                                                            retryAfter: http.value(forHTTPHeaderField: "Retry-After"),
                                                            retriesUsed: attempt) else {
                let object = (try? JSONSerialization.jsonObject(with: responseData)) as? [String: Any]
                throw AppFailure(object?["error"] as? String ?? "HTTP \(http.statusCode)")
            }
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
        throw AppFailure(L("error.response"))
    }
    func diarizationTurns(samples: [Float]) async throws -> [(speaker: Int, startMs: Int, endMs: Int)] {
        try await diarizationTurns(pcmS16le: Self.pcmS16le(samples))
    }

    func diarizationTurns(pcmS16le: Data) async throws -> [(speaker: Int, startMs: Int, endMs: Int)] {
        guard pcmS16le.count.isMultiple(of: MemoryLayout<Int16>.size) else {
            throw AppFailure(L("finder.diarization.invalid"))
        }
        let durationMs = pcmS16le.count / MemoryLayout<Int16>.size / 16
        let statusData = try await send("/v1/diarization", timeout: 30)
        let status = try JSONSerialization.jsonObject(with: statusData) as? [String: Any]
        let modes = status?["modes"] as? [String: Any]
        let nemotron = modes?["nemotron"] as? [String: Any]
        guard nemotron?["available"] as? Bool == true,
              nemotron?["model_available"] as? Bool == true else {
            throw AppFailure(L("finder.diarization.unavailable"))
        }
        var request = URLRequest(url: endpoint.appendingPathComponent("v1/audio/diarization"))
        request.httpMethod = "POST"
        request.timeoutInterval = 600
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue("s16le", forHTTPHeaderField: "X-Sample-Format")
        request.setValue("16000", forHTTPHeaderField: "X-Sample-Rate")
        request.setValue("1", forHTTPHeaderField: "X-Channel-Count")
        let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw AppFailure(L("error.token")) }
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.httpBody = pcmS16le
        let (responseData, response) = try await sendRequest(request)
        guard let http = response as? HTTPURLResponse else { throw AppFailure(L("error.response")) }
        guard (200..<300).contains(http.statusCode) else {
            let object = (try? JSONSerialization.jsonObject(with: responseData)) as? [String: Any]
            throw AppFailure(object?["error"] as? String ?? "HTTP \(http.statusCode)")
        }
        let object = try JSONSerialization.jsonObject(with: responseData) as? [String: Any]
        guard let rows = object?["turns"] as? [[String: Any]] else {
            throw AppFailure(L("finder.diarization.empty"))
        }
        return try rows.map { row in
            guard let speakerID = row["speaker_id"] as? String,
                  speakerID.hasPrefix("remote:"),
                  let start = row["start_ms"] as? Int,
                  let end = row["end_ms"] as? Int,
                  let speaker = Int(speakerID.dropFirst("remote:".count)),
                  speaker > 0, start >= 0, end > start, end <= durationMs else {
                throw AppFailure(L("finder.diarization.invalid"))
            }
            return (speaker, start, end)
        }.sorted { $0.startMs < $1.startMs }
    }

    nonisolated static func pcmS16le(_ samples: [Float]) -> Data {
        var data = Data(count: samples.count * 2)
        data.withUnsafeMutableBytes { raw in
            let dest = raw.bindMemory(to: Int16.self)
            for index in samples.indices {
                let sample = samples[index]
                let finite = sample.isFinite ? sample : 0
                let clipped = max(-1, min(1, finite))
                dest[index] = Int16((clipped * (clipped < 0 ? 32768 : 32767)).rounded()).littleEndian
            }
        }
        return data
    }
    func normalizeText(_ rawText: String, cleanup: Bool = true) async throws -> FinderNormalizationResponse {
        try await normalizeWithIdentity(rawText, cleanup: cleanup).value
    }

    func normalizeWithIdentity(_ rawText: String, cleanup: Bool = true) async throws -> (value: FinderNormalizationResponse, etag: String) {
        let data = try await send("/v1/text/normalize", body: [
            "text": rawText,
            "cleanup": cleanup,
            "suggest_similar": false,
            "suggest_repairs": false,
        ])
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["raw_text"] as? String == rawText,
              let text = object["text"] as? String,
              object["dictionary_revision"] as? Int != nil,
              let etag = object["dictionary_etag"] as? String,
              object["edits"] as? [[String: Any]] != nil,
              object["suggestions"] as? [[String: Any]] != nil,
              let warnings = object["warnings"] as? [String] else {
            throw AppFailure(L("error.response"))
        }
        let edits = object["edits"] as? [[String: Any]] ?? []
        return (FinderNormalizationResponse(text: text, warnings: warnings,
                                           editCount: edits.filter { ($0["reason"] as? String) == "dictionary alias" }.count), etag)
    }

    func formatText(_ rawText: String, segments: [TranscriptFormattingSegment] = [],
                    cleanup: Bool = true, paragraphPauseMs: UInt64 = 2_000,
                    applyDictionary: Bool = false) async throws -> TranscriptFormattingResult {
        let segmentObjects: [[String: Any]] = segments.map { segment in
            var value: [String: Any] = ["raw_text": segment.rawText]
            if let source = segment.source { value["source"] = source }
            if let streamID = segment.streamID { value["stream_id"] = streamID }
            if let speechStartMs = segment.speechStartMs { value["speech_start_ms"] = speechStartMs }
            if let lastVoiceMs = segment.lastVoiceMs { value["last_voice_ms"] = lastVoiceMs }
            if let endReason = segment.endReason { value["end_reason"] = endReason }
            if let speakerID = segment.speakerID { value["speaker_id"] = speakerID }
            return value
        }
        let data = try await send("/v1/text/format", body: [
            "text": rawText, "segments": segmentObjects, "cleanup": cleanup,
            "paragraph_pause_ms": paragraphPauseMs, "apply_dictionary": applyDictionary,
        ])
        return try JSONDecoder().decode(TranscriptFormattingResult.self, from: data)
    }
    private func send(_ path: String, body: [String: Any]? = nil,
                      authenticated: Bool = true, timeout: TimeInterval = 8) async throws -> Data {
        var request = URLRequest(url: endpoint.appendingPathComponent(String(path.dropFirst())))
        request.timeoutInterval = timeout
        if authenticated {
            let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { throw AppFailure(L("error.token")) }
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await sendRequest(request)
        guard let http = response as? HTTPURLResponse else { throw AppFailure(L("error.response")) }
        guard (200..<300).contains(http.statusCode) else {
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            throw AppFailure(object?["error"] as? String ?? "HTTP \(http.statusCode)")
        }
        return data
    }
}

enum FinderBatchRetryPolicy {
    static let maximumRetries = 2
    static let maximumDelay: TimeInterval = 5

    static func delay(statusCode: Int, retryAfter: String?, retriesUsed: Int) -> TimeInterval? {
        guard (statusCode == 429 || statusCode == 503), retriesUsed < maximumRetries else { return nil }
        let value = retryAfter.flatMap(parseRetryAfter) ?? 1
        return min(max(value, 0), maximumDelay)
    }

    private static func parseRetryAfter(_ value: String) -> TimeInterval? {
        if let seconds = TimeInterval(value) { return seconds }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
        return formatter.date(from: value)?.timeIntervalSinceNow
    }
}

final class RejectAllRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Current-login LaunchAgent; login persistence belongs to SMAppService.mainApp.
/// Keeping the plist out of ~/Library/LaunchAgents makes the two toggles independent.
@MainActor
final class AgentManager {
    private let launchctl = URL(fileURLWithPath: "/bin/launchctl")
    private var domain: String { "gui/\(getuid())" }
    private var target: String { "\(domain)/\(AppPaths.label)" }
    private var knownProcess: (pid: Int32, started: UInt64)?

    func processID() async -> Int32? {
        if let known = knownProcess {
            let sample = sr_sample_process(known.pid)
            if sample.available && sample.started == known.started { return known.pid }
            knownProcess = nil
        }
        guard let result = try? await Command.run(launchctl, ["print", target], timeout: 8), result.status == 0 else { return nil }
        for line in result.output.split(separator: "\n") {
            let parts = line.trimmingCharacters(in: .whitespaces).components(separatedBy: " = ")
            if parts.count == 2, parts[0] == "pid", let pid = Int32(parts[1]) {
                let sample = sr_sample_process(pid)
                if sample.available { knownProcess = (pid, sample.started) }
                return pid
            }
        }
        return nil
    }
    func start(idleSeconds: Int) async throws {
        for name in ["speech-runtime", "sr-worker"] {
            guard FileManager.default.isExecutableFile(atPath: AppPaths.executable(name).path) else {
                throw AppFailure(L("error.bundle") + " " + name)
            }
        }
        let result = try await Command.run(launchctl, ["print", target], timeout: 8)
        if result.status == 0 {
            let start = try await Command.run(launchctl, ["kickstart", target], timeout: 10)
            guard start.status == 0 else { throw AppFailure(start.output) }
            return
        }
        let plist = RuntimeFiles.agentPlist(binary: AppPaths.executable("speech-runtime").path,
            worker: AppPaths.executable("sr-worker").path, config: AppPaths.config.path,
            token: AppPaths.token.path, label: AppPaths.label, idleSeconds: idleSeconds)
        try AppPaths.writePrivate(PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0), to: AppPaths.agent)
        let start = try await Command.run(launchctl, ["bootstrap", domain, AppPaths.agent.path], timeout: 15)
        guard start.status == 0 else { throw AppFailure(L("error.launch") + "\n" + start.output) }
    }
    func stop() async throws {
        let present = try await Command.run(launchctl, ["print", target], timeout: 8)
        guard present.status == 0 else { return }
        let stop = try await Command.run(launchctl, ["bootout", target], timeout: 15)
        guard stop.status == 0 else { throw AppFailure(L("error.stop") + "\n" + stop.output) }
        knownProcess = nil
        try? FileManager.default.removeItem(at: AppPaths.agent)
    }
}
#endif
