import Foundation
import XCTest
@testable import SpeechRuntimeCore

final class ASRReadinessTests: XCTestCase {
    private var directory: URL!
    private var worker: WorkerClient?

    override func tearDown() async throws {
        await worker?.stop()
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func startWorker() async throws -> Router {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let executable = directory.appendingPathComponent("worker")
        let script = #"""
        #!/bin/sh
        cd "${0%/*}" || exit 1
        loaded=false
        while IFS= read -r line; do
            id=${line#*'"id":'}; id=${id%%[!0-9]*}
            op=${line#*'"op":"'}; op=${op%%\"*}
            printf '%s\n' "$op" >> calls
            type=ok
            case $op in
                cancel)
                    job=${line#*'"job":'}; job=${job%%[!0-9]*}
                    printf '%s\n' "$job" >> cancelled
                    result='{"cancelled":true}'
                    ;;
                load)
                    (
                        i=0
                        while [ ! -f release-load ] && [ "$i" -lt 500 ]; do sleep .01; i=$((i+1)); done
                        printf '{"type":"ok","id":%s,"result":{"loaded":"alpha","device":"ane","load_ms":12}}\n' "$id"
                    ) &
                    loaded=loading
                    continue
                    ;;
                unload) loaded=false; result='{"unloaded":"alpha"}' ;;
                stats)
                    rows='[]'
                    if [ "$loaded" != false ] && [ -f release-load ]; then
                        rows='[{"model":"alpha","loaded":true,"device":"ane"}]'
                    fi
                    result='{"sessions":0,"ending_sessions":0,"memory":{},"models":'"$rows"'}'
                    ;;
                transcribe|session_open|session_audio|session_end|session_cancel)
                    if [ "$op" = transcribe ] && [ -f hold ]; then
                        printf '%s\n' "$id" >> submitted
                        continue
                    fi
                    if [ "$loaded" = false ] || [ ! -f release-load ]; then
                        type=error; message='cold model'
                    elif [ "$op" = session_open ]; then
                        session=${line#*'"session":"'}; session=${session%%\"*}
                        result='{"session_open":"'"$session"'"}'
                    elif [ "$op" = session_audio ]; then
                        session=${line#*'"session":"'}; session=${session%%\"*}
                        if [ -f reject-audio ]; then
                            type=error; message='worker rejected audio'
                        else
                            result='{"session_audio":"'"$session"'"}'
                        fi
                    elif [ "$op" = session_end ]; then
                        session=${line#*'"session":"'}; session=${session%%\"*}
                        result='{"session_end":"'"$session"'","ending":true,"pending":0}'
                    elif [ "$op" = session_cancel ]; then
                        session=${line#*'"session":"'}; session=${session%%\"*}
                        result='{"session_cancel":"'"$session"'"}'
                    else
                        if [ -f crash ]; then
                            [ "$(cat crash)" != once ] || rm crash
                            exit 42
                        fi
                        case $line in *'"language":"fail"'*) type=error; message='invalid model language';; esac
                        result='{"text":"ready","asr_ms":1,"queue_ms":0,"tokens":[]}'
                    fi
                    ;;
                *) type=error; message='unexpected operation' ;;
            esac
            if [ "$type" = ok ]; then
                printf '{"type":"ok","id":%s,"result":%s}\n' "$id" "$result"
            else
                printf '{"type":"error","id":%s,"message":"%s"}\n' "$id" "$message"
            fi
        done
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let client = WorkerClient(workerPath: executable.path) { _ in }
        worker = client
        try await client.start()
        let config = RuntimeConfig(jsonObject: ["models": ["alpha": ["path": "/model", "backend": "ane"]]])
        return Router(token: AuthToken(value: "test"), worker: client, config: { config }, idle: IdlePolicy(), log: { _ in })
    }

    private func calls() -> [Substring] {
        let text = try? String(contentsOf: directory.appendingPathComponent("calls"), encoding: .utf8)
        return (text ?? "").split(separator: "\n")
    }

    func testDifferentBackendCannotReuseResidentModel() async throws {
        _ = try await startWorker()
        try Data().write(to: directory.appendingPathComponent("release-load"))
        let client = try XCTUnwrap(worker)
        _ = try await client.load(model: "alpha", path: "/model", backend: "ane")
        do {
            _ = try await client.load(model: "alpha", path: "/model", backend: "cpu")
            XCTFail("an explicit CPU request must not reuse an ANE resident")
        } catch { XCTAssertTrue(String(describing: error).contains("different path/backend")) }
        do {
            _ = try await client.load(model: "alpha", path: "/model", backend: "typo")
            XCTFail("unknown backend must not become Auto")
        } catch { XCTAssertTrue(String(describing: error).contains("unknown ASR backend")) }
        XCTAssertEqual(calls().filter { $0 == "load" }.count, 1)
    }

    private func request(_ path: String, method: String = "POST", language: String? = nil) -> HTTPRequest {
        let audio = path == "/v1/audio/transcriptions"
        var query = audio ? ["model": "alpha", "priority": "interactive"] : [:]
        query["language"] = language
        return HTTPRequest(method: method, path: path, query: query,
                           headers: ["authorization": "Bearer test", "x-sample-format": "s16le"],
                           body: audio ? Data([0, 0]) : Data(#"{"model":"alpha"}"#.utf8))
    }

    private func json(_ response: HTTPResponse) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    }

    func testConcurrentColdRequestsShareLoadAndPublishLoading() async throws {
        let router = try await startWorker()
        let release = directory.appendingPathComponent("release-load")
        // Always unblock the fake load on an assertion or thrown decoding error.
        defer { try? Data().write(to: release) }
        let warm = Task { await router.handle(request("/v1/models/load")) }
        let deadline = Date().addingTimeInterval(2)
        while !calls().contains("load"), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(calls().contains("load"))
        let oneShot = Task { await router.handle(request("/v1/audio/transcriptions")) }
        let stream = Task { await router.handle(request("/v1/streams")) }
        let modelList = try await json(router.handle(request("/v1/models", method: "GET")))
        let health = try await json(router.handle(request("/health", method: "GET")))
        let unload = await router.handle(request("/v1/models/unload"))
        XCTAssertEqual(unload.status, 400)
        for source in [modelList, try XCTUnwrap(health["worker"] as? [String: Any])] {
            let row = try XCTUnwrap((source["models"] as? [[String: Any]])?.first)
            XCTAssertEqual(row["model"] as? String, "alpha")
            XCTAssertEqual(row["loading"] as? Bool, true)
            XCTAssertEqual(row["loaded"] as? Bool, false)
        }
        try Data().write(to: release)
        let responses = await [warm.value, oneShot.value, stream.value]
        XCTAssertEqual(responses.map(\.status), [200, 200, 200])
        let beforeHot = calls()
        XCTAssertEqual(beforeHot.filter { $0 == "load" }.count, 1)
        XCTAssertFalse(beforeHot.contains("unload"), "an unload must not overtake a cold load")
        let hot = await router.handle(request("/v1/audio/transcriptions"))
        XCTAssertEqual(hot.status, 200)
        XCTAssertEqual(Array(calls().dropFirst(beforeHot.count)), ["transcribe"])
    }

    func testOneShotRetriesOnlyOnRestartAndAtMostOnce() async throws {
        let router = try await startWorker()
        try Data().write(to: directory.appendingPathComponent("release-load"))
        let crash = directory.appendingPathComponent("crash")
        try Data("once".utf8).write(to: crash)
        let recovered = await router.handle(request("/v1/audio/transcriptions"))
        XCTAssertEqual(recovered.status, 200)
        XCTAssertEqual(try json(recovered)["text"] as? String, "ready")
        XCTAssertEqual(calls(), ["load", "transcribe", "load", "transcribe"])

        let failed = await router.handle(request("/v1/audio/transcriptions", language: "fail"))
        XCTAssertEqual(failed.status, 400)
        XCTAssertEqual(try json(failed)["error"] as? String, "invalid model language")
        XCTAssertEqual(calls().count, 5)

        try Data("always".utf8).write(to: crash)
        let crashed = await router.handle(request("/v1/audio/transcriptions"))
        XCTAssertNotEqual(crashed.status, 200)
        XCTAssertEqual(Array(calls().dropFirst(5)), ["transcribe", "load", "transcribe"])
    }

    func testStreamingAudioNormalizesDeclaredRateAndKeepsPerStreamTotals() async throws {
        let router = try await startWorker()
        try Data().write(to: directory.appendingPathComponent("release-load"))
        let firstOpen = await router.handle(request("/v1/streams"))
        let secondOpen = await router.handle(request("/v1/streams"))
        let firstID = try XCTUnwrap(try json(firstOpen)["stream"] as? String)
        let secondID = try XCTUnwrap(try json(secondOpen)["stream"] as? String)

        func chunk(stream: String, rate: String) -> HTTPRequest {
            var body = Data()
            for _ in 0..<480 {
                for value in [Int16(8_192), Int16(0)] {
                    body.append(contentsOf: withUnsafeBytes(of: value.littleEndian) { Array($0) })
                }
            }
            return HTTPRequest(method: "POST", path: "/v1/streams/audio", query: ["stream": stream],
                               headers: ["authorization": "Bearer test", "x-sample-format": "s16le",
                                         "x-sample-rate": rate, "x-channel-count": "2"], body: body)
        }

        let firstChunk = try json(await router.handle(chunk(stream: firstID, rate: "48000")))
        let secondStreamFirstChunk = try json(await router.handle(chunk(stream: secondID, rate: "16000")))
        let firstStreamSecondChunk = try json(await router.handle(chunk(stream: firstID, rate: "48000")))

        XCTAssertGreaterThan(firstChunk["samples"] as? Int ?? 0, 140)
        XCTAssertLessThan(firstChunk["samples"] as? Int ?? 0, 160, "resampler keeps a short filter tail until finish")
        XCTAssertEqual(secondStreamFirstChunk["samples"] as? Int, 480)
        XCTAssertGreaterThan(firstStreamSecondChunk["samples"] as? Int ?? 0, 300)
        XCTAssertLessThan(firstStreamSecondChunk["samples"] as? Int ?? 0, 320)
        XCTAssertEqual(calls().filter { $0 == "session_audio" }.count, 3)
    }

    func testWorkerRejectedStreamChunkRetiresConverterStateAndRejectsRetry() async throws {
        let router = try await startWorker()
        try Data().write(to: directory.appendingPathComponent("release-load"))
        let opened = await router.handle(request("/v1/streams"))
        let id = try XCTUnwrap(try json(opened)["stream"] as? String)
        try Data().write(to: directory.appendingPathComponent("reject-audio"))
        let audio = HTTPRequest(method: "POST", path: "/v1/streams/audio", query: ["stream": id],
                                headers: ["authorization": "Bearer test", "x-sample-format": "s16le"],
                                body: Data([0, 0]))

        let rejected = await router.handle(audio)
        let retry = await router.handle(audio)

        XCTAssertEqual(rejected.status, 400)
        XCTAssertTrue(try json(rejected)["error"] as? String == "worker rejected audio")
        XCTAssertEqual(retry.status, 400)
        XCTAssertTrue((try json(retry)["error"] as? String)?.contains("not active") == true)
        XCTAssertEqual(calls().filter { $0 == "session_audio" }.count, 1)
    }

    func testTranscriptionAcceptsOpenAIStyleMultipartUpload() async throws {
        let router = try await startWorker()
        try Data().write(to: directory.appendingPathComponent("release-load"))
        let boundary = "screenpipe-test-boundary"
        var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\nalpha\r\n".utf8)
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\nru\r\n".utf8))
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        let samples = (0..<4_800).map { Float(sin(2 * Double.pi * 440 * Double($0) / 48_000)) }
        body.append(Audio.wav16(samples: samples, sampleRate: 48_000))
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        let request = HTTPRequest(
            method: "POST", path: "/v1/audio/transcriptions", query: [:],
            headers: ["authorization": "Bearer test", "content-type": "multipart/form-data; boundary=\(boundary)",
                      "x-sample-rate": "invalid", "x-channel-count": "invalid"],
            body: body
        )

        let response = await router.handle(request)
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(try json(response)["text"] as? String, "ready")
        XCTAssertEqual(calls(), ["load", "transcribe"])
    }
}

extension ASRReadinessTests {
    func testInvalidASRParametersFailBeforeLoadingModel() async throws {
        let router = try await startWorker()
        let audio = request("/v1/audio/transcriptions")
        for (key, value) in [("priority", "Batch"), ("priority", ""), ("window_ms", "0"),
                             ("window_ms", "-1"), ("window_ms", "4294967296"), ("window_ms", "3s")] {
            var query = audio.query
            query[key] = value
            let result = await router.handle(HTTPRequest(method: "POST", path: audio.path, query: query,
                                                         headers: audio.headers, body: audio.body))
            XCTAssertEqual(result.status, 400, "\(key)=\(value)")
        }
        let configs: [Any] = ["wrong", ["max_utterance_ms": "10s"], ["min_silence_ms": true],
                              ["post_roll_ms": 0.1], ["pre_roll_ms": -1], ["enter_threshold": 1.5],
                              ["exit_threshold": false], ["source": 1], ["diarization": [:]]]
        for config in configs {
            let body = try JSONSerialization.data(withJSONObject: ["model": "alpha", "config": config])
            let result = await router.handle(HTTPRequest(method: "POST", path: "/v1/streams", query: [:],
                                                         headers: audio.headers, body: body))
            XCTAssertEqual(result.status, 400, "\(config)")
        }
        XCTAssertFalse(calls().contains("load"))
        XCTAssertThrowsError(try ASRParameters.transcription(query: [:], fields: ["priority": "typo"]))
        XCTAssertEqual(try ASRParameters.transcription(query: [:], fields: [:]).priority, "batch")
        XCTAssertNoThrow(try ASRParameters.stream(["config": ["pre_roll_ms": 0, "enter_threshold": 0.5]]))
        try Data().write(to: directory.appendingPathComponent("release-load"))
        let valid = await router.handle(audio)
        XCTAssertEqual(valid.status, 200)
    }

    private func waitForIDs(_ name: String, count: Int) async throws -> [String] {
        let url = directory.appendingPathComponent(name)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        repeat {
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                let ids = text.split(separator: "\n").map(String.init)
                if ids.count >= count { return ids }
            }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        throw RuntimeError.message("missing worker calls in \(name)")
    }

    func testAbandonedTranscriptionsCancelMatchingWorkerJobs() async throws {
        _ = try await startWorker()
        let client = try XCTUnwrap(worker)
        try Data().write(to: directory.appendingPathComponent("hold"))
        let task = Task { try await client.request(["op": "transcribe"], timeout: 10) }
        _ = try await waitForIDs("submitted", count: 1)
        task.cancel()
        do { _ = try await task.value; XCTFail("expected cancellation") }
        catch is CancellationError {}
        _ = try await waitForIDs("cancelled", count: 1)
        do { _ = try await client.request(["op": "transcribe"], timeout: 0.1); XCTFail("expected timeout") }
        catch { XCTAssertTrue(String(describing: error).contains("timed out")) }
        let submitted = try await waitForIDs("submitted", count: 2)
        let cancelled = try await waitForIDs("cancelled", count: 2)
        XCTAssertEqual(Set(submitted).count, 2)
        XCTAssertEqual(submitted, cancelled)
        _ = try await client.stats()
    }
}
