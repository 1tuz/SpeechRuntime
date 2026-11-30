import Foundation
import XCTest
@testable import SpeechRuntimeCore

/// API tests for the speech-enhancement endpoints (`POST /v1/audio/enhance`,
/// `/v1/enhance/streams…`) plus `EnhanceHost` plumbing driven by a fake
/// `/bin/sh` sidecar. The guards run with a non-existent sidecar so they need
/// no model; the plumbing tests prove id matching and the crash-restart path.
final class EnhanceAPITests: XCTestCase {
    private var workDir: URL!
    private var hosts: [EnhanceHost] = []
    /// Routers whose host started a fake sidecar: a live child would outlive the test.
    private var routers: [Router] = []

    override func setUp() {
        workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("enhance-api-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        // Kill the fake sidecars: a live child keeps xctest from exiting.
        for host in hosts { await host.stop() }
        for router in routers { await router.enhance.stop() }
        try? FileManager.default.removeItem(at: workDir)
    }

    private func track(_ host: EnhanceHost) -> EnhanceHost {
        hosts.append(host)
        return host
    }

    /// The component lock lives in the per-test directory: tests never touch the
    /// installed Application Support layout.
    private var lockFile: URL { workDir.appendingPathComponent("local-vqe.test.lock") }

    private func makeRouter(binary: String? = nil, bundle: URL? = nil) -> Router {
        var spec: [String: Any] = ["models": [:]]
        if let binary {
            var enhancement: [String: Any] = ["binary": binary]
            if let bundle { enhancement["model"] = bundle.path }
            spec["enhancement"] = enhancement
        }
        let snapshot = RuntimeConfig(jsonObject: spec)
        let router = Router(
            token: AuthToken(value: "test-token"),
            worker: WorkerClient(workerPath: "/nonexistent/sr-worker") { _ in },
            config: { snapshot },
            idle: IdlePolicy(),
            voices: VoiceStore(),
            enhance: EnhanceHost(binaryPath: binary ?? "", lockURL: lockFile, log: { _ in }),
            log: { _ in }
        )
        routers.append(router)
        return router
    }

    private func request(
        _ method: String, _ path: String, body: Any? = nil,
        token: String = "test-token", rawBody: Data? = nil,
        contentType: String? = nil, query: [String: String] = [:], format: String? = nil
    ) -> HTTPRequest {
        var headers = ["authorization": "Bearer \(token)"]
        // The enhancement routes branch on Content-Type, so JSON bodies must say so;
        // a Data body stays raw (no content type), exactly like a real client.
        if let contentType {
            headers["content-type"] = contentType
        } else if body != nil, !(body is Data), rawBody == nil {
            headers["content-type"] = "application/json"
        }
        if let format { headers["x-sample-format"] = format }
        let payload = rawBody ?? (body as? Data)
            ?? body.flatMap { try? JSONSerialization.data(withJSONObject: $0) } ?? Data()
        return HTTPRequest(method: method, path: path, query: query, headers: headers, body: payload)
    }

    private func text(_ response: HTTPResponse) -> String {
        String(data: response.body, encoding: .utf8) ?? ""
    }

    private func json(_ response: HTTPResponse) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    }

    /// Canonical 44-byte RIFF/WAVE header around 16-bit mono PCM.
    private func wav(rate: UInt32, pcm: [Int16]) -> Data {
        var wav = Data()
        let dataBytes = pcm.count * 2
        let total = 36 + dataBytes
        func append(_ s: String) { wav.append(contentsOf: Array(s.utf8)) }
        func appendU16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        func appendU32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        append("RIFF"); appendU32(UInt32(total)); append("WAVE")
        append("fmt "); appendU32(16); appendU16(1); appendU16(1)
        appendU32(rate); appendU32(rate * 2); appendU16(2); appendU16(16)
        append("data"); appendU32(UInt32(dataBytes))
        for sample in pcm { withUnsafeBytes(of: sample.littleEndian) { wav.append(contentsOf: $0) } }
        return wav
    }

    private func s16le(_ pcm: [Int16]) -> Data {
        var data = Data(capacity: pcm.count * 2)
        for sample in pcm { withUnsafeBytes(of: sample.littleEndian) { data.append(contentsOf: $0) } }
        return data
    }

    /// One float32 sample as raw little-endian bytes.
    private func f32le(_ samples: [Float]) -> Data {
        var data = Data(capacity: samples.count * 4)
        for sample in samples { withUnsafeBytes(of: sample.bitPattern.littleEndian) { data.append(contentsOf: $0) } }
        return data
    }

    // MARK: - Fake sidecar and bundle

    /// Echoes the protocol contract: every request gets `{"id":N,"ok":{"pong":true}}`.
    private func fakeSidecar(delaySeconds: Double = 0) throws -> String {
        let url = workDir.appendingPathComponent("fake-enhance")
        try """
        #!/bin/sh
        while IFS= read -r line; do
          sleep \"\(delaySeconds)\"
          id=$(printf '%s' "$line" | sed -E 's/.*"id":([0-9]+).*/\\1/')
          printf '{"id":%s,"ok":{"pong":true}}\\n' "$id"
        done
        """.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    private func crashingSidecar() throws -> String {
        let url = workDir.appendingPathComponent("crashing-enhance")
        try "#!/bin/sh\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    /// A structurally valid compiled-bundle directory (contents are irrelevant:
    /// only the daemon's file probe looks at them here).
    private func makeBundle() throws -> URL {
        let bundle = workDir.appendingPathComponent("fake.mlmodelc", isDirectory: true)
        for relative in ["analytics/coremldata.bin", "coremldata.bin", "model.mil", "weights/weight.bin"] {
            let file = bundle.appendingPathComponent(relative)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: file)
        }
        return bundle
    }

    // MARK: - Auth

    func testEnhanceRoutesRequireBearerToken() async {
        let router = makeRouter()
        for (method, path) in [
            ("POST", "/v1/audio/enhance"),
            ("POST", "/v1/enhance/streams"),
            ("POST", "/v1/enhance/streams/audio"),
            ("POST", "/v1/enhance/streams/end"),
            ("DELETE", "/v1/enhance/streams"),
        ] {
            let response = await router.handle(request(method, path, body: [:], token: "wrong"))
            XCTAssertEqual(response.status, 401, "\(method) \(path)")
        }
    }

    // MARK: - Explicit-model invariant

    func testEnhanceRejectsUnknownModelInsteadOfFallingBack() async throws {
        let router = makeRouter()
        let response = await router.handle(
            request("POST", "/v1/audio/enhance", body: ["model": "denoiser-pro"]))
        XCTAssertEqual(response.status, 400)
        XCTAssertTrue(text(response).contains("unknown enhancement model"), text(response))
    }

    // MARK: - Availability

    func testEnhanceFailsExplicitlyWithoutSidecar() async throws {
        let router = makeRouter(binary: "/nonexistent/sr-enhance")
        let mic = try XCTUnwrap(f32le([0.1]).base64EncodedString() as String?)
        let response = await router.handle(request(
            "POST", "/v1/audio/enhance",
            body: ["mic_base64": mic, "sample_format": "f32le"]))
        XCTAssertEqual(response.status, 400)
        XCTAssertTrue(text(response).contains("not found"), text(response))
    }

    // MARK: - Audio guards

    func testOneShotEnhanceNormalizesNon16kHzAudioBeforeSidecar() async throws {
        let router = makeRouter(binary: "/nonexistent/sr-enhance")
        let response = await router.handle(
            request("POST", "/v1/audio/enhance", body: wav(rate: 48_000, pcm: [Int16](repeating: 0, count: 480))))
        XCTAssertEqual(response.status, 400)
        XCTAssertTrue(text(response).contains("not found"), text(response))
    }

    func testEnhanceRejectsEmptyAudio() async throws {
        let router = makeRouter(binary: "/nonexistent/sr-enhance")
        let response = await router.handle(request(
            "POST", "/v1/audio/enhance", rawBody: Data(),
            contentType: "application/octet-stream", format: "s16le"))
        XCTAssertEqual(response.status, 400)
        XCTAssertTrue(text(response).contains("empty audio"), text(response))
    }

    func testEnhanceRejectsAudioOver600Seconds() async throws {
        let router = makeRouter(binary: "/nonexistent/sr-enhance")
        // 10_000_000 samples = 625 s: just past the cap.
        let audio = s16le([Int16](repeating: 0, count: 10_000_000))
        let response = await router.handle(request(
            "POST", "/v1/audio/enhance",
            body: ["mic_base64": audio.base64EncodedString(), "sample_format": "s16le"]))
        XCTAssertEqual(response.status, 413)
        XCTAssertTrue(text(response).contains("10-minute request limit"), text(response))
    }

    // MARK: - Reference alignment helper

    func testAlignedReferenceIsPaddedOrTruncatedToMicLength() {
        XCTAssertEqual(
            Router.alignedReference([1, 2, 3], to: [Float](repeating: 0, count: 5)),
            [1, 2, 3, 0, 0], "a short reference is zero-padded")
        XCTAssertEqual(
            Router.alignedReference([1, 2, 3, 4, 5], to: [0, 0]),
            [1, 2], "a long reference is truncated")
        XCTAssertEqual(
            Router.alignedReference([1, 2], to: [0, 0]),
            [1, 2], "matching length passes through")
        XCTAssertNil(Router.alignedReference(nil, to: [0]), "absent reference stays absent")
    }

    // MARK: - Audio encoding

    func testWav16ProducesCanonicalHeaderAndClamps() throws {
        let data = Audio.wav16(samples: [0.5, -1.0, 2.0], sampleRate: 16_000)
        XCTAssertEqual(data.count, 44 + 3 * 2)
        XCTAssertEqual(String(data: data[0..<4], encoding: .ascii), "RIFF")
        XCTAssertEqual(data[8..<12], Data("WAVE".utf8))
        // RIFF size covers everything after the first 8 bytes.
        XCTAssertEqual(data.u32(4), UInt32(36 + 6))
        XCTAssertEqual(data.u32(24), 16_000, "sample rate")
        XCTAssertEqual(data.u32(28), 32_000, "byte rate")
        XCTAssertEqual(data.u32(40), 6, "data chunk size")
        let samples: [Int16] = data[44...].withUnsafeBytes { raw in
            (0..<3).map { Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)) }
        }
        XCTAssertEqual(samples[0], 16_384, "0.5 scaled by 32_767 and rounded")
        XCTAssertEqual(samples[1], -32_767)
        XCTAssertEqual(samples[2], 32_767, "out-of-range input clamps instead of wrapping")
    }

    func testEncodeF32LERoundTrips() throws {
        let original: [Float] = [0.25, -0.5, 1.0, 0.0]
        let encoded = Audio.encodeF32LE(original)
        let data = try XCTUnwrap(Data(base64Encoded: encoded))
        XCTAssertEqual(data.count, original.count * 4)
        let decoded: [Float] = data.withUnsafeBytes { raw in
            (0..<original.count).map { Float(bitPattern: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)) }
        }
        XCTAssertEqual(decoded, original)
    }

    // MARK: - Body caps

    func testBodyLimitReturnsTheDocumentedCaps() {
        XCTAssertEqual(Router.bodyLimit(for: "POST", path: "/v1/audio/enhance"), Router.enhanceBodyBytes)
        XCTAssertEqual(Router.bodyLimit(for: "POST", path: "/v1/enhance/streams/audio"), Router.enhanceBodyBytes)
        XCTAssertEqual(Router.bodyLimit(for: "POST", path: "/v1/audio/align"), Router.alignBodyBytes)
        XCTAssertEqual(Router.bodyLimit(for: "POST", path: "/v1/audio/diarization"), Router.diarizationBodyBytes)
        XCTAssertEqual(Router.bodyLimit(for: "POST", path: "/v1/audio/transcriptions"), HTTPServer.Limits.bodyBytes)
        XCTAssertEqual(Router.enhanceBodyBytes, 128 * 1024 * 1024)
        XCTAssertEqual(Router.alignBodyBytes, 32 * 1024 * 1024)
    }

    // MARK: - Features listing

    func testFeaturesReportAvailabilityFromFilesAndDocumentedConstants() async throws {
        let router = makeRouter()
        let payload = try json(await router.handle(request("GET", "/v1/audio/features")))
        let alignment = try XCTUnwrap(payload["word_alignment"] as? [String: Any])
        XCTAssertEqual(alignment["available"] as? Bool,
                       FileManager.default.fileExists(atPath: Paths.alignmentModel.path),
                       "availability must come from the asset, not a constant")
        XCTAssertEqual(alignment["loaded"] as? Bool, false)
        XCTAssertEqual(alignment["model"] as? String, "gigaam-multilingual-ctc")
        XCTAssertEqual(alignment["engine"] as? String, "GigaAM Multilingual CTC")
        XCTAssertEqual(alignment["backend"] as? String, "gpu")
        XCTAssertEqual(alignment["resolution_ms"] as? Int, 40)
        XCTAssertEqual(alignment["max_audio_ms"] as? Int, 25000)
        XCTAssertEqual(alignment["languages"] as? [String], ["ru", "en", "kk", "ky", "uz"])

        let enhancement = try XCTUnwrap(payload["enhancement"] as? [String: Any])
        XCTAssertEqual(enhancement["available"] as? Bool, false,
                       "no sidecar binary is configured, so the feature is unavailable")
        XCTAssertEqual(enhancement["loaded"] as? Bool, false)
        XCTAssertEqual(enhancement["model"] as? String, "local-vqe")
        XCTAssertEqual(enhancement["engine"] as? String, EnhanceHost.engine)
        XCTAssertEqual(enhancement["sample_rate"] as? Int, 16000)
        XCTAssertEqual(enhancement["max_audio_ms"] as? Int, 600000)
        XCTAssertEqual(enhancement["streaming"] as? Bool, true)
    }

    func testFeaturesReportEnhancementAvailabilityFromTheFiles() async throws {
        let router = makeRouter(binary: try fakeSidecar(), bundle: try makeBundle())
        let payload = try json(await router.handle(request("GET", "/v1/audio/features")))
        let enhancement = try XCTUnwrap(payload["enhancement"] as? [String: Any])
        XCTAssertEqual(enhancement["available"] as? Bool, true,
                       "an executable sidecar plus a structurally valid bundle means available")
    }

    // MARK: - Bundle probe

    func testIsModelAvailableChecksEveryPinnedFile() throws {
        let bundle = try makeBundle()
        XCTAssertTrue(EnhanceHost.isModelAvailable(bundle))
        try FileManager.default.removeItem(at: bundle.appendingPathComponent("model.mil"))
        XCTAssertFalse(EnhanceHost.isModelAvailable(bundle), "a missing pinned file means unavailable")
        let empty = bundle.appendingPathComponent("model.mil")
        try Data().write(to: empty)
        XCTAssertFalse(EnhanceHost.isModelAvailable(bundle), "an empty pinned file means unavailable")
    }

    // MARK: - Fake-sidecar plumbing

    func testEnhanceHostMatchesRepliesByIDAndStaysLoaded() async throws {
        let host = track(EnhanceHost(binaryPath: try fakeSidecar(), lockURL: lockFile, log: { _ in }))
        let reply = try await host.request(["op": "ping"], timeout: 5)
        // The lock is held for exactly as long as the model is resident.
        let lock = try ExclusiveProbe(path: lockFile.path)
        XCTAssertTrue(lock.tryLock(), "nothing is loaded yet, so the lock must be free")
        lock.unlock()
        XCTAssertEqual(reply["pong"] as? Bool, true, "the reply must be matched back to the request id")
        try await host.ensureLoaded(bundle: workDir)
        let stats = await host.stats()
        XCTAssertEqual(stats["loaded"] as? Bool, true)
        XCTAssertEqual(stats["streams"] as? Int, 0)
        XCTAssertGreaterThan(stats["pid"] as? Int32 ?? -1, 0, "a running sidecar must report its pid")
        let idle = await host.idleSeconds
        XCTAssertLessThan(idle, 5, "a request must refresh the activity timestamp")
        // Resident model: an installer's LOCK_EX|LOCK_NB must fail fast.
        XCTAssertFalse(lock.tryLock(), "a resident model must hold the component lock")
        try await host.unload()
        XCTAssertTrue(lock.tryLock(), "unload must release the component lock")
        lock.unlock()
    }

    func testEnhancementSidecarPendingRequestsHaveAFixedCap() async throws {
        let host = track(EnhanceHost(binaryPath: try fakeSidecar(delaySeconds: 0.08), lockURL: lockFile, log: { _ in }))
        let requests = (0..<17).map { _ in
            Task { try await host.request(["op": "ping"], timeout: 5) }
        }
        var failures = 0
        for request in requests {
            if case .failure = await request.result { failures += 1 }
        }
        XCTAssertEqual(failures, 1, "the seventeenth simultaneous IPC request must be rejected")
    }

    func testCancelledEnhancementWaiterKeepsChildWorkPinnedUntilReply() async throws {
        let bundle = try makeBundle()
        let host = track(EnhanceHost(binaryPath: try fakeSidecar(delaySeconds: 0.5), lockURL: lockFile, log: { _ in }))
        try await host.ensureLoaded(bundle: bundle)
        let call = Task { try await host.request(["op": "enhance"], timeout: 5) }
        let started = await waitForEnhancement({ await host.pendingRequestCount == 1 })
        XCTAssertTrue(started)
        call.cancel()
        _ = await call.result

        do {
            _ = try await host.unload()
            XCTFail("unload must not race work still executing in the sidecar")
        } catch let error as ResourceLimitError {
            XCTAssertEqual(error.status, 503)
            XCTAssertTrue(error.description.contains("in use"), "got \(error)")
        }

        let activeAfterCancel = await host.activeWireRequestCount
        XCTAssertEqual(activeAfterCancel, 1, "canceling only detaches the waiter")
        let finished = await waitForEnhancement({ await host.activeWireRequestCount == 0 })
        XCTAssertTrue(finished, "the late reply releases the child-work pin")
        _ = try await host.unload()
    }

    private func waitForEnhancement(
        timeout: TimeInterval = 4,
        _ condition: () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    /// Idle unload must spare an open stream: a silent client still owns its session.
    func testIdleUnloadSparesAnOpenStream() async throws {
        let host = track(EnhanceHost(binaryPath: try fakeSidecar(), lockURL: lockFile, log: { _ in }))
        let id = try await host.streamOpen(bundle: workDir)
        await host.unloadIdle()
        var stats = await host.stats()
        XCTAssertEqual(stats["loaded"] as? Bool, true, "an open stream keeps the model resident")
        XCTAssertEqual(stats["streams"] as? Int, 1)
        // The fake sidecar answers every op with `{"pong":true}`, so the stream is
        // dropped with the best-effort close rather than a flush that expects samples.
        await host.streamCancel(id: id)
        stats = await host.stats()
        XCTAssertEqual(stats["streams"] as? Int, 0, "the cancel forgets the stream")
        await host.unloadIdle()
        stats = await host.stats()
        XCTAssertEqual(stats["loaded"] as? Bool, false, "with no stream left the idle unload proceeds")
    }

    func testExplicitUnloadRefusesAnOpenEnhancementStream() async throws {
        let host = track(EnhanceHost(binaryPath: try fakeSidecar(), lockURL: lockFile, log: { _ in }))
        let stream = try await host.streamOpen(bundle: workDir)
        do {
            _ = try await host.unload()
            XCTFail("an open stream still owns the resident model")
        } catch let error as ResourceLimitError {
            XCTAssertEqual(error.status, 503)
        }

        await host.streamCancel(id: stream)
        _ = try await host.unload()
    }

    func testEnhanceHostReportsSidecarExitAndRestartsOnTheNextCall() async throws {
        let host = track(EnhanceHost(binaryPath: try crashingSidecar(), lockURL: lockFile, log: { _ in }))
        do {
            _ = try await host.enhance(mic: [0.1], reference: nil, bundle: workDir)
            XCTFail("a sidecar that exits immediately must fail the request")
        } catch let error as RuntimeError {
            XCTAssertTrue(
                error.description.contains("enhancement sidecar exited during the request"),
                "got \(error)")
        }
        // The next call must start a fresh process (and fail the same way).
        do {
            _ = try await host.enhance(mic: [0.1], reference: nil, bundle: workDir)
            XCTFail("the crashing sidecar must fail again")
        } catch let error as RuntimeError {
            XCTAssertTrue(error.description.contains("enhancement sidecar exited during the request"))
        }
        let stats = await host.stats()
        XCTAssertEqual(stats["restarts"] as? Int, 2, "each crash must be counted")
    }

    func testStreamRoutesWorkOverFakeSidecar() async throws {
        let bundle = try makeBundle()
        let router = makeRouter(binary: try fakeSidecar(), bundle: bundle)
        let opened = try json(await router.handle(request("POST", "/v1/enhance/streams", body: [:])))
        let id = try XCTUnwrap(opened["stream"] as? String)
        XCTAssertEqual(opened["model"] as? String, "local-vqe")
        let stats = await router.enhance.stats()
        XCTAssertEqual(stats["streams"] as? Int, 1)
        let cancelled = try json(await router.handle(
            request("DELETE", "/v1/enhance/streams", query: ["stream": id])))
        XCTAssertEqual(cancelled["cancelled"] as? Bool, true)
        let afterCancel = await router.enhance.stats()
        XCTAssertEqual(afterCancel["streams"] as? Int, 0)
    }

    func testUnloadRouteHandlesOptionalResidentNames() async throws {
        let bundle = try makeBundle()
        let router = makeRouter(binary: try fakeSidecar(), bundle: bundle)
        let opened = try json(await router.handle(request("POST", "/v1/enhance/streams", body: [:])))
        let stream = try XCTUnwrap(opened["stream"] as? String)
        let blocked = await router.handle(
            request("POST", "/v1/models/unload", body: ["model": "local-vqe"]))
        XCTAssertEqual(blocked.status, 503, "an open stream pins its model")
        let activeStats = await router.enhance.stats()
        XCTAssertEqual(activeStats["loaded"] as? Bool, true)

        _ = await router.handle(request("DELETE", "/v1/enhance/streams", query: ["stream": stream]))
        let unloaded = try json(await router.handle(
            request("POST", "/v1/models/unload", body: ["model": "local-vqe"])))
        XCTAssertEqual(unloaded["model"] as? String, "local-vqe")
        let stats = await router.enhance.stats()
        XCTAssertEqual(stats["loaded"] as? Bool, false, "unload must clear the resident model")
        let after = await router.enhance.stats()
        XCTAssertEqual(after["streams"] as? Int, 0, "unload closes all streams")
    }
}

/// Minimal flock(2) probe: LOCK_EX | LOCK_NB, released on deinit.
private final class ExclusiveProbe {
    private let fd: Int32
    init(path: String) throws {
        fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }
    func tryLock() -> Bool { flock(fd, LOCK_EX | LOCK_NB) == 0 }
    func unlock() { flock(fd, LOCK_UN) }
    deinit { close(fd) }
}
