import Foundation
import XCTest
@testable import SpeechRuntimeCore

final class HTTPTests: XCTestCase {
    func testLargeBodyArrivesIntactAcrossSocketReceives() async throws {
        let payload = Data(repeating: 0xA5, count: 12_800_000)
        let port = UInt16.random(in: 50_000...60_000)
        let server = try HTTPServer(port: port) { request in
            .json(["matches": request.body == payload])
        }
        server.start()
        defer { server.stop() }

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/audio/diarization")!)
        request.httpMethod = "POST"
        request.httpBody = payload
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Bool])
        XCTAssertEqual(result["matches"], true)
    }

    func testBodyLeaseHolderRejectsReservationInstalledAfterTimeoutRelease() {
        let budget = HTTPBodyAdmissionGate(capacityBytes: 64)
        let holder = HTTPBodyLeaseHolder()
        let reservation = try! XCTUnwrap(budget.acquire(bytes: 32))

        holder.release()
        XCTAssertFalse(holder.install(reservation), "a timed-out upload cannot install a new body lease")
        XCTAssertEqual(budget.reservedBytes, 0, "the losing reservation must be released")
    }

    func testASRResponseBudgetsCoverFinalDrainAndCancelAbandonedTranscriptions() throws {
        let end = HTTPRequest(method: "POST", path: "/v1/streams/end", query: [:], headers: [:], body: Data())
        let batch = HTTPRequest(method: "POST", path: "/v1/audio/transcriptions", query: [:], headers: [:], body: Data())
        XCTAssertGreaterThan(try XCTUnwrap(HTTPServer.Limits.asrResponseTimeout(end)),
                             WorkerClient.audioPushTimeout + WorkerClient.endAckTimeout + WorkerClient.sessionDrainTimeout)
        XCTAssertGreaterThanOrEqual(WorkerClient.sessionDrainTimeout, 132)
        XCTAssertFalse(HTTPServer.Limits.cancelsHandlerTask(end))
        XCTAssertTrue(HTTPServer.Limits.cancelsHandlerTask(batch))
        XCTAssertGreaterThan(try XCTUnwrap(HTTPServer.Limits.asrResponseTimeout(batch)), WorkerClient.transcribeBudget)
    }

    func testTtsRoutesUseBudgetsMatchingSidecarWork() {
        let load = HTTPRequest(method: "POST", path: "/v1/tts/models/load", query: [:], headers: [:], body: Data())
        let synthesize = HTTPRequest(method: "POST", path: "/v1/tts/synthesize", query: [:], headers: [:], body: Data())

        XCTAssertEqual(HTTPServer.Limits.asrResponseTimeout(load), TtsHost.loadTimeout + 5)
        XCTAssertEqual(HTTPServer.Limits.asrResponseTimeout(synthesize),
                       TtsHost.loadTimeout + TtsHost.synthesizeTimeout + 5)
        XCTAssertTrue(HTTPServer.Limits.cancelsHandlerTask(load))
        XCTAssertTrue(HTTPServer.Limits.cancelsHandlerTask(synthesize))
    }

    private func parsed(_ raw: Data, file: StaticString = #filePath, line: UInt = #line) throws -> HTTPServer.Parsed {
        switch HTTPServer.parse(raw) {
        case .ready(let parsed): return parsed
        case .incomplete: XCTFail("expected a complete request", file: file, line: line)
        case .rejected(let failure): XCTFail("expected a complete request, got \(failure)", file: file, line: line)
        }
        throw XCTSkip("unreachable")
    }

    private func rejected(_ raw: Data, file: StaticString = #filePath, line: UInt = #line) -> HTTPServer.ParseFailure? {
        switch HTTPServer.parse(raw) {
        case .rejected(let failure): return failure
        case .ready: XCTFail("expected rejection", file: file, line: line)
        case .incomplete: XCTFail("expected rejection, got incomplete", file: file, line: line)
        }
        return nil
    }

    func testParsesRequestLineQueryAndBody() throws {
        var raw = Data("POST /v1/streams/audio?stream=abc&lang=ru HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer t\r\nContent-Length: 4\r\n\r\n".utf8)
        raw.append(Data([1, 2, 3, 4]))
        let parsed = try parsed(raw)
        XCTAssertEqual(parsed.request.method, "POST")
        XCTAssertEqual(parsed.request.path, "/v1/streams/audio")
        XCTAssertEqual(parsed.request.query["stream"], "abc")
        XCTAssertEqual(parsed.request.query["lang"], "ru")
        XCTAssertEqual(parsed.request.headers["authorization"], "Bearer t")
        XCTAssertEqual(parsed.request.body, Data([1, 2, 3, 4]))
    }

    func testWaitsForCompleteBody() throws {
        let partial = Data("POST /x HTTP/1.1\r\nContent-Length: 10\r\n\r\nshort".utf8)
        guard case .ready(let parsed) = HTTPServer.parse(partial) else {
            return XCTFail("header block is complete; the body is not")
        }
        XCTAssertEqual(parsed.contentLength, 10)
        XCTAssertEqual(parsed.request.body.count, 0, "body is only complete when Content-Length bytes arrived")
    }

    func testReceiveAccumulatorPreservesFramingAcrossFragments() throws {
        let header = Data("POST /x HTTP/1.1\r\nContent-Length: 6\r\n\r\n".utf8)
        let accumulator = HTTPReceiveBuffer()
        accumulator.append(header)
        guard case .ready(let partial) = HTTPServer.parse(accumulator.snapshot()) else {
            return XCTFail("a complete header with a partial body should be ready for more bytes")
        }
        XCTAssertEqual(partial.request.body.count, 0)
        accumulator.reserveCapacity(partial.headerByteCount + partial.contentLength)

        accumulator.append(Data("ab".utf8))
        guard case .ready(let stillPartial) = HTTPServer.parse(accumulator.snapshot()) else {
            return XCTFail("a body fragment shorter than Content-Length must remain incomplete")
        }
        XCTAssertEqual(stillPartial.request.body.count, 0)

        accumulator.append(Data("cdef".utf8))
        guard case .ready(let complete) = HTTPServer.parse(accumulator.snapshot()) else {
            return XCTFail("the accumulated body should complete at Content-Length")
        }
        XCTAssertEqual(complete.request.body, Data("abcdef".utf8))
        XCTAssertEqual(accumulator.count, header.count + 6)
    }

    func testEmptyQueryValueDoesNotCrashOrDropTheKey() throws {
        let parsed = try parsed(Data("GET /v1/streams/events?stream=&wait= HTTP/1.1\r\n\r\n".utf8))
        XCTAssertEqual(parsed.request.query["stream"], "")
        XCTAssertEqual(parsed.request.query["wait"], "")
    }

    func testRejectsNegativeContentLength() {
        // `Int("-1")` used to be accepted, and a negative length reached a slice offset.
        XCTAssertEqual(rejected(Data("POST /x HTTP/1.1\r\nContent-Length: -1\r\n\r\n".utf8)), .invalidContentLength)
    }

    func testRejectsNonNumericContentLength() {
        XCTAssertEqual(rejected(Data("POST /x HTTP/1.1\r\nContent-Length: 5x\r\n\r\n".utf8)), .invalidContentLength)
        XCTAssertEqual(rejected(Data("POST /x HTTP/1.1\r\nContent-Length: +5\r\n\r\n".utf8)), .invalidContentLength)
        XCTAssertEqual(rejected(Data("POST /x HTTP/1.1\r\nContent-Length:\r\n\r\n".utf8)), .invalidContentLength)
    }

    func testAcceptsRepeatedEqualContentLength() throws {
        let parsed = try parsed(Data("POST /x HTTP/1.1\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\n".utf8))
        XCTAssertEqual(parsed.contentLength, 2)
    }

    func testRejectsConflictingContentLength() {
        let raw = Data("POST /x HTTP/1.1\r\nContent-Length: 2\r\nContent-Length: 3\r\n\r\n".utf8)
        XCTAssertEqual(rejected(raw), .duplicateContentLength)
    }

    func testRejectsTransferEncoding() {
        let raw = Data("POST /x HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
        XCTAssertEqual(rejected(raw), .unsupportedTransferEncoding)
        XCTAssertEqual(rejected(raw)?.status, 501)
    }

    func testRejectsOversizedDeclaredBody() {
        let raw = Data("POST /x HTTP/1.1\r\nContent-Length: \(HTTPServer.Limits.bodyBytes + 1)\r\n\r\n".utf8)
        XCTAssertEqual(rejected(raw), .bodyTooLarge)
        XCTAssertEqual(rejected(raw)?.status, 413)
    }

    func testRejectsTooManyHeaders() {
        var raw = Data("POST /x HTTP/1.1\r\n".utf8)
        for index in 0...HTTPServer.Limits.headerCount { raw.append(Data("X-\(index): 1\r\n".utf8)) }
        raw.append(Data("\r\n".utf8))
        XCTAssertEqual(rejected(raw), .tooManyHeaders)
    }

    func testRejectsHeaderBlockWithoutTerminatorPastLimit() {
        let raw = Data(repeating: 0x41, count: HTTPServer.Limits.headerBytes + 1)
        XCTAssertEqual(rejected(raw), .headersTooLarge)
        XCTAssertEqual(rejected(raw)?.status, 431)
    }

    /// Same limit, but the oversized block arrives together with its terminator: the
    /// unterminated-prefix check never runs, so the framed head has to be measured too.
    func testRejectsTerminatedHeaderBlockPastLimit() {
        let padding = String(repeating: "a", count: HTTPServer.Limits.headerBytes)
        let raw = Data("POST /x HTTP/1.1\r\nX-Pad: \(padding)\r\n\r\n".utf8)
        XCTAssertEqual(rejected(raw), .headersTooLarge)
        XCTAssertEqual(rejected(raw)?.status, 431)
    }

    /// The limit is a ceiling, not a boundary that rejects a legal maximal request.
    func testAcceptsHeaderBlockAtLimit() throws {
        let overhead = "POST /x HTTP/1.1\r\nX-Pad: \r\n\r\n".utf8.count
        let padding = String(repeating: "a", count: HTTPServer.Limits.headerBytes - overhead)
        let raw = Data("POST /x HTTP/1.1\r\nX-Pad: \(padding)\r\n\r\n".utf8)
        XCTAssertEqual(raw.count, HTTPServer.Limits.headerBytes)
        let request = try parsed(raw).request
        XCTAssertEqual(request.path, "/x")
        XCTAssertEqual(request.headers["x-pad"]?.count, padding.count)
    }

    func testRejectsFoldedHeaderLine() {
        XCTAssertEqual(rejected(Data("POST /x HTTP/1.1\r\nX-A: 1\r\n  folded\r\n\r\n".utf8)), .malformedHeader)
    }

    func testRejectsHeaderLineWithoutColon() {
        XCTAssertEqual(rejected(Data("POST /x HTTP/1.1\r\nnonsense\r\n\r\n".utf8)), .malformedHeader)
    }

    func testRejectsNonHTTP1VersionAndEmptyRequestLine() {
        XCTAssertEqual(rejected(Data("POST /x HTTP/2.0\r\n\r\n".utf8)), .malformedRequestLine)
        XCTAssertEqual(rejected(Data("GET\r\n\r\n".utf8)), .malformedRequestLine)
    }

    func testTokenComparisonRejectsWrongToken() {
        let token = AuthToken(value: "secret-token-value")
        XCTAssertTrue(token.matches("Bearer secret-token-value"))
        XCTAssertFalse(token.matches("Bearer secret-token-valuE"))
        XCTAssertFalse(token.matches("Bearer short"))
        XCTAssertFalse(token.matches(nil))
        XCTAssertFalse(token.matches("secret-token-value"))
    }
}

final class AudioTests: XCTestCase {
    func testParsesMultipartFieldsAndBinaryFile() throws {
        let boundary = "sr-boundary"
        var body = Data()
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\nalpha\r\n".utf8))
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        let audio = Data([0, 255, 13, 10, 1, 2, 3])
        body.append(audio)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        let parsed = try MultipartFormData.parse(body, boundary: XCTUnwrap(MultipartFormData.boundary(from: "multipart/form-data; boundary=\(boundary)")))
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[0].name, "model")
        XCTAssertEqual(String(data: parsed[0].data, encoding: .utf8), "alpha")
        XCTAssertEqual(parsed[1].name, "file")
        XCTAssertEqual(parsed[1].filename, "audio.wav")
        XCTAssertEqual(parsed[1].data, audio)
    }

    func testRejectsMultipartWithoutBoundaryOrFile() throws {
        XCTAssertThrowsError(try MultipartFormData.boundary(from: "multipart/form-data"))
        let boundary = Data("x".utf8)
        XCTAssertTrue(try MultipartFormData.parse(Data("--x--".utf8), boundary: boundary).isEmpty)
    }

    func testResamplesDeviceRateWavToRuntimeRate() throws {
        let source = (0..<4_800).map { Float(sin(2 * Double.pi * 440 * Double($0) / 48_000)) }
        let converted = try Audio.resample(source, from: 48_000, to: 16_000)
        XCTAssertTrue((1_598...1_602).contains(converted.count), "got \(converted.count) samples")
        XCTAssertTrue(converted.allSatisfy(\.isFinite))
    }

    func testReportsMp3AsUnsupportedAudio() {
        XCTAssertThrowsError(try Audio.decode(body: Data("ID3header".utf8), rawFormat: nil)) { error in
            XCTAssertTrue(String(describing: error).contains("MP3 audio is not supported"))
        }
    }

    func testDecodes16BitMonoWAV() throws {
        let samples: [Int16] = [0, 16_384, -16_384, 32_767]
        let data = makeWAV(samples: samples, channels: 1, rate: 16_000, bits: 16)
        let decoded = try Audio.decode(body: data, rawFormat: nil)
        XCTAssertEqual(decoded.sampleRate, 16_000)
        XCTAssertEqual(decoded.samples.count, 4)
        XCTAssertEqual(decoded.samples[1], 0.5, accuracy: 1e-4)
        XCTAssertEqual(decoded.samples[2], -0.5, accuracy: 1e-4)
    }

    func testDownmixesStereoByAveraging() throws {
        // left = 1.0, right = 0.0
        var body = Data()
        body.append(Data([0x00, 0x40, 0x00, 0x00])) // 16384, 0
        let data = makeWAV(payload: body, channels: 2, rate: 16_000, bits: 16)
        let decoded = try Audio.decode(body: data, rawFormat: nil)
        XCTAssertEqual(decoded.samples.count, 1)
        XCTAssertEqual(decoded.samples[0], 0.25, accuracy: 1e-4)
    }

    func testRejectsNonWAVWithoutFormatHeader() {
        XCTAssertThrowsError(try Audio.decode(body: Data([0, 1, 2, 3]), rawFormat: nil))
    }

    func testDecodesRawS16LE() throws {
        var body = Data()
        for value in [Int16(0), 16_384] { body.append(contentsOf: withUnsafeBytes(of: value.littleEndian) { Array($0) }) }
        let decoded = try Audio.decode(body: body, rawFormat: "s16le")
        XCTAssertEqual(decoded.samples, [0, 0.5])
    }

    func testNormalizesWAVUsingItsDeclaredRateAnd24BitDepth() throws {
        var payload = Data()
        for value: Int32 in [0, 0x3F_FFFF, 0x7F_FFFF] {
            let packed = UInt32(bitPattern: value)
            payload.append(UInt8(packed & 0xff))
            payload.append(UInt8((packed >> 8) & 0xff))
            payload.append(UInt8((packed >> 16) & 0xff))
        }
        let wav = makeWAV(payload: payload, channels: 1, rate: 48_000, bits: 24)

        let normalized = try Audio.normalize(body: wav, rawFormat: nil)

        XCTAssertEqual(normalized.sampleRate, 16_000)
        XCTAssertEqual(normalized.samples.count, 1, "three 48 kHz frames become one 16 kHz frame")
        XCTAssertGreaterThan(normalized.samples[0], 0.1)
    }

    func testRawFormatUsesProvidedInputRateAndChannelCount() throws {
        var body = Data()
        // 480 frames at 48 kHz: full left, silent right.
        for _ in 0..<480 {
            for value in [Int16.max, Int16(0)] {
                body.append(contentsOf: withUnsafeBytes(of: value.littleEndian) { Array($0) })
            }
        }

        let input = try Audio.decodeBuffer(body: body, rawFormat: "s16le", sampleRate: 48_000, channelCount: 2)
        let normalized = try AudioNormalizer.normalize(input)

        XCTAssertEqual(normalized.count, 160, accuracy: 2)
        XCTAssertEqual(normalized[40], 0.5, accuracy: 0.02)
    }

    func testMalformedWAVBitDepthIsRejectedWithoutIntegerOverflow() {
        var wav = makeWAV(payload: Data(), channels: 32, rate: 16_000, bits: 16)
        wav[34] = 0xff
        wav[35] = 0xff
        XCTAssertThrowsError(try Audio.decodeWAV(wav))
    }

    func testRawFloatNonFiniteSamplesAreSanitized() throws {
        let values: [Float] = [.nan, .infinity, -.infinity, 0.25]
        var body = Data()
        for value in values {
            var bits = value.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { body.append(contentsOf: $0) }
        }
        let decoded = try Audio.decode(body: body, rawFormat: "f32le")
        XCTAssertEqual(decoded.samples, [0, 0, 0, 0.25])
    }

    private func makeWAV(samples: [Int16], channels: UInt16, rate: UInt32, bits: UInt16) -> Data {
        var payload = Data()
        for value in samples { payload.append(contentsOf: withUnsafeBytes(of: value.littleEndian) { Array($0) }) }
        return makeWAV(payload: payload, channels: channels, rate: rate, bits: bits)
    }

    private func makeWAV(payload: Data, channels: UInt16, rate: UInt32, bits: UInt16) -> Data {
        var out = Data("RIFF".utf8)
        out.append(contentsOf: withUnsafeBytes(of: UInt32(36 + payload.count).littleEndian) { Array($0) })
        out.append(Data("WAVEfmt ".utf8))
        out.append(contentsOf: withUnsafeBytes(of: UInt32(16).littleEndian) { Array($0) })
        out.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian) { Array($0) })
        out.append(contentsOf: withUnsafeBytes(of: channels.littleEndian) { Array($0) })
        out.append(contentsOf: withUnsafeBytes(of: rate.littleEndian) { Array($0) })
        out.append(contentsOf: withUnsafeBytes(of: (rate * UInt32(channels) * UInt32(bits / 8)).littleEndian) { Array($0) })
        out.append(contentsOf: withUnsafeBytes(of: (channels * bits / 8).littleEndian) { Array($0) })
        out.append(contentsOf: withUnsafeBytes(of: bits.littleEndian) { Array($0) })
        out.append(Data("data".utf8))
        out.append(contentsOf: withUnsafeBytes(of: UInt32(payload.count).littleEndian) { Array($0) })
        out.append(payload)
        return out
    }
}
