import CryptoKit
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
            let result = try TranscriptNormalizer.normalize(
                input.text, document: snapshot.document,
                cleanup: input.cleanup ?? true,
                suggestSimilar: input.suggestSimilar ?? false,
                suggestRepairs: input.suggestRepairs ?? false
            )
            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            var payload = try JSONSerialization.jsonObject(with: encoder.encode(result)) as? [String: Any] ?? [:]
            var warnings = result.warnings
            if let warning = snapshot.warning { warnings.append(warning) }
            if snapshot.sourceData == nil {
                warnings.append("No saved dictionary. Open the Dictionary window to create one.")
            }
            payload["warnings"] = warnings
            // Manual edits need not update revision. This content digest identifies the actual
            // last-good bytes used by this request, without exposing the dictionary contents.
            payload["dictionary_etag"] = snapshot.sourceData.map {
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
}

private struct TextNormalizationRequest: Decodable {
    let text: String
    let cleanup: Bool?
    let suggestSimilar: Bool?
    let suggestRepairs: Bool?
}
