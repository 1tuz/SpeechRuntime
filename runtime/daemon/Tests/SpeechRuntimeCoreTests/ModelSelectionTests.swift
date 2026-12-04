import Foundation
import XCTest
@testable import SpeechRuntimeCore

final class ModelSelectionTests: XCTestCase {
    func testDiarizationDefaultsToGPUButPreservesExplicitCPU() {
        XCTAssertEqual(RuntimeConfig(jsonObject: [:]).diarizationBackend, "gpu")
        XCTAssertEqual(RuntimeConfig(jsonObject: ["diarization": [:]]).diarizationBackend, "gpu")
        XCTAssertEqual(RuntimeConfig(jsonObject: ["diarization": ["backend": "cpu"]]).diarizationBackend, "cpu")
    }

    func testExplicitIDsNeverFollowDefaultAndOpenSessionKeepsResolvedID() async throws {
        let selection = ModelSelection(model: "parakeet-ultra", configURL: nil)
        let openSessionModel = try await selection.resolve("runtime-default")
        try await selection.select("gigaam-v4-rnnt")
        let next = try await selection.resolve("runtime-default")
        let explicit = try await selection.resolve("parakeet-ultra")
        XCTAssertEqual(openSessionModel, "parakeet-ultra")
        XCTAssertEqual(next, "gigaam-v4-rnnt")
        XCTAssertEqual(explicit, "parakeet-ultra")
    }

    func testSelectionPersistsWithoutDroppingOptionalComponents() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        let original: [String: Any] = [
            "models": ["gigaam-v4-rnnt": ["path": "/local/model.gguf", "backend": "cpu"]],
            "tts": ["binary": "/tts"], "diarization": ["backend": "cpu"], "batchChunkMs": 8000,
        ]
        try JSONSerialization.data(withJSONObject: original).write(to: url)
        let selection = ModelSelection(model: nil, configURL: url)
        try await selection.select("gigaam-v4-rnnt")
        let updated = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(updated["defaultModel"] as? String, "gigaam-v4-rnnt")
        XCTAssertEqual((updated["tts"] as? [String: String])?["binary"], "/tts")
        XCTAssertEqual((updated["diarization"] as? [String: String])?["backend"], "cpu")
        XCTAssertEqual(updated["batchChunkMs"] as? Int, 8000)
        do {
            try await selection.select("missing")
            XCTFail("an absent saved model must not become the default")
        } catch {}
        let retained = await selection.model
        XCTAssertEqual(retained, "gigaam-v4-rnnt")
    }

    func testNullDefaultDoesNotFallbackAndCapabilitiesRemainHonest() async {
        let config = RuntimeConfig(jsonObject: [
            "defaultModel": NSNull(), "models": ["parakeet-ultra": ["path": "/local/model.gguf"]],
        ])
        XCTAssertNil(config.defaultModel)
        let selection = ModelSelection(model: config.defaultModel, configURL: nil)
        do {
            _ = try await selection.resolve("runtime-default")
            XCTFail("missing default must fail")
        } catch {}
        let caps = Router.capabilities(for: "gigaam-v4-rnnt")
        XCTAssertEqual(caps["word_timestamps"] as? Bool, false)
        XCTAssertEqual(caps["interim_results"] as? Bool, false)
        XCTAssertEqual(caps["native_streaming"] as? Bool, false)
        XCTAssertEqual(caps["streaming_sessions"] as? Bool, true)
    }
}
