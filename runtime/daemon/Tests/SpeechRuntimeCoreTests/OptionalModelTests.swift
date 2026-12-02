import Foundation
import XCTest
@testable import SpeechRuntimeCore

/// Smart Turn is not declared as an ASR model, so it has no `Resident` entry.
/// It still follows the idle policy after explicit use.
final class OptionalModelTests: XCTestCase {
    private var directory: URL!
    private var worker: WorkerClient?

    override func tearDown() async throws {
        await worker?.stop()
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    /// Records every operation, answers `turn`, and models residency with a
    /// marker file: `unload` succeeds only while the marker exists.
    private func startWorker() async throws -> WorkerClient {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let executable = directory.appendingPathComponent("worker")
        let script = #"""
        #!/bin/sh
        cd "${0%/*}" || exit 1
        while IFS= read -r line; do
            id=${line#*'"id":'}; id=${id%%[!0-9]*}
            op=${line#*'"op":"'}; op=${op%%\"*}
            model=${line#*'"model":"'}; model=${model%%\"*}
            printf '%s %s\n' "$op" "$model" >> calls
            case $op in
                turn) touch resident; result='{"probability":0.1,"is_turn_complete":false,"inference_ms":1,"audio_ms":62}' ;;
                unload)
                    if [ -f resident ]; then
                        rm -f resident; result='{"unloaded":"'"$model"'"}'
                    else
                        printf '{"type":"error","id":%s,"message":"model \"%s\" is not loaded"}\n' "$id" "$model"
                        continue
                    fi ;;
                *) printf '{"type":"error","id":%s,"message":"unexpected operation"}\n' "$id"; continue ;;
            esac
            printf '{"type":"ok","id":%s,"result":%s}\n' "$id" "$result"
        done
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let client = WorkerClient(workerPath: executable.path) { _ in }
        worker = client
        try await client.start()
        return client
    }

    private func calls() -> [String] {
        let text = try? String(contentsOf: directory.appendingPathComponent("calls"), encoding: .utf8)
        return (text ?? "").split(separator: "\n").map(String.init)
    }

    private func resident() -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent("resident").path)
    }

    func testTurnModelIsUnloadedAfterIdle() async throws {
        let client = try await startWorker()
        _ = try await client.turn(pcm: [0], model: "smart-turn", path: "/pinned.onnx")
        XCTAssertTrue(resident())
        await client.unloadIdleModels(after: 0, keeping: [])
        XCTAssertFalse(resident(), "an idle optional model must be unloaded like an ASR model")
        XCTAssertEqual(calls().last, "unload smart-turn")
        // Nothing is tracked any more: a second sweep must not talk to the worker again.
        await client.unloadIdleModels(after: 0, keeping: [])
        XCTAssertEqual(calls().filter { $0 == "unload smart-turn" }.count, 1)
    }

    func testRecentUseKeepsTheModelResident() async throws {
        let client = try await startWorker()
        _ = try await client.turn(pcm: [0], model: "smart-turn", path: "/pinned.onnx")
        await client.unloadIdleModels(after: 3_600, keeping: [])
        XCTAssertTrue(resident(), "a model used a moment ago stays loaded")
        XCTAssertFalse(calls().contains("unload smart-turn"))
    }

    func testUntrackedModelIsNeverUnloaded() async throws {
        let client = try await startWorker()
        await client.unloadIdleModels(after: 0, keeping: [])
        XCTAssertEqual(calls(), [], "a sweep with no optional use must not touch the worker")
    }
}
