import CryptoKit
import CoreFoundation
import Foundation
import SpeechTextTools

extension Router {
    /// A separate endpoint keeps the published {text} response and explicit client rules of
    /// /v1/text/postprocess intact. No audio, model inference, or automatic client opt-in.
    func normalizeText(_ request: HTTPRequest) async -> HTTPResponse {
        guard request.body.count <= Self.bodyLimit(for: request.method, path: request.path) else {
            return .error("normalization request exceeds 1 MiB", status: 413)
        }
        guard let rawObject = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else {
            return .error("request must be a JSON object", status: 400)
        }
        guard !rawObject.keys.contains("profiles") else {
            return .error("profiles are no longer supported; dictionary is global", status: 400)
        }
        let input: TextNormalizationRequest
        do {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            input = try decoder.decode(TextNormalizationRequest.self, from: request.body)
        } catch {
            return .error("text is required; options must be booleans", status: 400)
        }
        guard input.text.count <= 100_000 else {
            return .error("text exceeds the limit of 100000 characters", status: 400)
        }
        do {
            let snapshot = try await dictionaryStore.load()
            let effective = effectiveDictionary(snapshot)
            let result = try TranscriptNormalizer.normalize(
                input.text, document: effective.document,
                cleanup: input.cleanup ?? true,
                suggestSimilar: input.suggestSimilar ?? false,
                suggestRepairs: input.suggestRepairs ?? false
            )
            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            var payload = try JSONSerialization.jsonObject(with: encoder.encode(result)) as? [String: Any] ?? [:]
            var warnings = result.warnings
            if let warning = snapshot.warning { warnings.append(warning) }
            if let warning = effective.warning { warnings.append(warning) }
            if snapshot.sourceData == nil && effective.document.entries.isEmpty {
                warnings.append("No saved dictionary. Open the Dictionary window to create one.")
            }
            payload["warnings"] = warnings
            // Preserve the local-only ETag contract; include the actual effective
            // document when a community snapshot contributes rules.
            let effectiveEncoder = JSONEncoder(); effectiveEncoder.outputFormatting = [.sortedKeys]
            let effectiveData = effective.document == snapshot.document ? snapshot.sourceData : try effectiveEncoder.encode(effective.document)
            payload["dictionary_etag"] = effectiveData.map {
                SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined()
            } ?? "missing"
            log("text normalize chars_in=\(input.text.count) chars_out=\(result.text.count) edits=\(result.edits.count)")
            return .json(payload)
        } catch DictionaryError.busy {
            return .error("dictionary is busy; retry the request", status: 503)
        } catch DictionaryError.invalid(let message) {
            return .error(message, status: 400)
        } catch {
            // File/access failures are server errors. Neither transcripts nor dictionary
            // contents are logged here; malformed-file fallback is reported in warnings.
            return .error(error.localizedDescription, status: 500)
        }
    }

    func formatText(_ request: HTTPRequest) async -> HTTPResponse {
        guard request.body.count <= Self.bodyLimit(for: request.method, path: request.path) else {
            return .error("format request exceeds 4 MiB", status: 413)
        }
        guard let raw = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              let text = raw["text"] as? String else {
            return .error("text is required; request must be a JSON object", status: 400)
        }
        do {
            let options = try formattingOptions(raw: raw)
            let segments = try formattingSegments(raw["segments"])
            let result = try await formattedTranscript(rawText: text, segments: segments, options: options)
            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            let payload = try JSONSerialization.jsonObject(with: encoder.encode(result)) as? [String: Any] ?? [:]
            return .json(payload)
        } catch DictionaryError.busy {
            return .error("dictionary is busy; retry the request", status: 503)
        } catch DictionaryError.invalid(let message) {
            return .error(message, status: 400)
        } catch let error as RuntimeError {
            return .error(error.description, status: 400)
        } catch {
            return .error(error.localizedDescription, status: 500)
        }
    }

    func formattedTranscript(rawText: String, segments: [TranscriptFormattingSegment] = [],
                             options: TranscriptFormattingOptions) async throws -> TranscriptFormattingResult {
        let ticket = profiler?.begin()
        var succeeded = false
        defer { profiler?.finish(ticket, stage: .textFormat, succeeded: succeeded) }
        var document: DictionaryDocument?
        var warnings: [String] = []
        if options.applyDictionary {
            let loaded = try await dictionaryStore.load()
            let effective = effectiveDictionary(loaded)
            document = effective.document
            warnings = [loaded.warning, effective.warning].compactMap { $0 }
        }
        var result = try TranscriptFormatter.format(rawText: rawText, segments: segments,
                                                    document: document, options: options)
        if !warnings.isEmpty {
            result = TranscriptFormattingResult(rawText: result.rawText, formattedText: result.formattedText,
                                                segments: result.segments, dictionaryRevision: result.dictionaryRevision,
                                                edits: result.edits, warnings: result.warnings + warnings)
        }
        succeeded = true
        return result
    }

    private func effectiveDictionary(_ local: DictionarySnapshot) -> (document: DictionaryDocument, warning: String?) {
        let cacheURL = dictionaryStore.url.deletingLastPathComponent().appendingPathComponent("community-dictionary-cache.json")
        do { return (try CommunityDictionaryCache.effective(local: local.document, at: cacheURL), nil) }
        catch { return (local.document, "Community dictionary unavailable; personal dictionary retained.") }
    }

    func formattingOptions(query: [String: String], fields: [String: String]) throws -> TranscriptFormattingOptions {
        var raw: [String: Any] = [:]
        for key in ["cleanup", "apply_dictionary", "paragraph_pause_ms"] {
            if let value = fields[key] ?? query[key] { raw[key] = value }
        }
        return try formattingOptions(raw: raw)
    }

    func formattingOptions(raw: [String: Any]) throws -> TranscriptFormattingOptions {
        let cleanup = try optionalBoolean(raw["cleanup"], name: "cleanup") ?? false
        let applyDictionary = try optionalBoolean(raw["apply_dictionary"] ?? raw["applyDictionary"], name: "apply_dictionary") ?? false
        let pauseValue = raw["paragraph_pause_ms"] ?? raw["paragraphPauseMs"]
        let pause = try optionalUInt64(pauseValue, name: "paragraph_pause_ms") ?? 2_000
        guard pause <= 600_000 else { throw RuntimeError.message("paragraph_pause_ms must be at most 600000") }
        return TranscriptFormattingOptions(cleanup: cleanup, paragraphPauseMs: pause,
                                           applyDictionary: applyDictionary)
    }

    func formattingSegments(_ value: Any?) throws -> [TranscriptFormattingSegment] {
        guard let value else { return [] }
        guard let rawSegments = value as? [[String: Any]], rawSegments.count <= TranscriptFormatter.maximumSegments else {
            throw RuntimeError.message("segments must be an array of at most \(TranscriptFormatter.maximumSegments) items")
        }
        return try rawSegments.enumerated().map { index, item in
            guard let text = item["raw_text"] as? String ?? item["rawText"] as? String else {
                throw RuntimeError.message("segment \(index) requires raw_text")
            }
            return TranscriptFormattingSegment(
                rawText: text,
                source: item["source"] as? String,
                streamID: item["stream_id"] as? String ?? item["streamID"] as? String,
                speechStartMs: try optionalUInt64(item["speech_start_ms"] ?? item["speechStartMs"], name: "speech_start_ms"),
                lastVoiceMs: try optionalUInt64(item["last_voice_ms"] ?? item["lastVoiceMs"], name: "last_voice_ms"),
                endReason: item["end_reason"] as? String ?? item["endReason"] as? String,
                speakerID: item["speaker_id"] as? String ?? item["speakerID"] as? String
            )
        }
    }

    func optionalBoolean(_ value: Any?, name: String) throws -> Bool? {
        guard let value else { return nil }
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue }
        if let text = value as? String {
            switch text.lowercased() {
            case "true", "1": return true
            case "false", "0": return false
            default: break
            }
        }
        throw RuntimeError.message("\(name) must be a boolean")
    }

    func optionalUInt64(_ value: Any?, name: String) throws -> UInt64? {
        guard let value else { return nil }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            let double = number.doubleValue
            guard double.isFinite, double >= 0, double.rounded(.towardZero) == double,
                  double < 18_446_744_073_709_551_616 else {
                throw RuntimeError.message("\(name) must be a non-negative integer")
            }
            return number.uint64Value
        }
        if let text = value as? String, let parsed = UInt64(text) { return parsed }
        throw RuntimeError.message("\(name) must be a non-negative integer")
    }

    static func formattingJSON<T: Encodable>(_ value: T) throws -> Any {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try JSONSerialization.jsonObject(with: encoder.encode(value))
    }
}

private struct TextNormalizationRequest: Decodable {
    let text: String
    let cleanup: Bool?
    let suggestSimilar: Bool?
    let suggestRepairs: Bool?
}
