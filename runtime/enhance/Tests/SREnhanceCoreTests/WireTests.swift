import XCTest

@testable import SREnhanceCore

final class WireTests: XCTestCase {

    private let opNames: [(raw: String, op: Op)] = [
        ("ping", .ping),
        ("load", .load),
        ("enhance", .enhance),
        ("stream_open", .streamOpen),
        ("stream_audio", .streamAudio),
        ("stream_flush", .streamFlush),
        ("stream_close", .streamClose),
        ("unload", .unload),
        ("stats", .stats),
    ]

    func testDecodeEachOp() throws {
        for (raw, expected) in opNames {
            let request = try Wire.decodeRequest(#"{"id":9,"op":"\#(raw)"}"#)
            XCTAssertEqual(request.op, expected, raw)
            XCTAssertEqual(request.id, 9, raw)
            XCTAssertNil(request.path, raw)
            XCTAssertNil(request.pcm, raw)
            XCTAssertNil(request.reference, raw)
            XCTAssertNil(request.stream, raw)
        }
    }

    func testDecodeFields() throws {
        let enhance = try Wire.decodeRequest(
            #"{"id":4,"op":"enhance","pcm":"AAAAAA==","reference":"AQAAAA=="}"#)
        XCTAssertEqual(enhance.op, .enhance)
        XCTAssertEqual(enhance.pcm, "AAAAAA==")
        XCTAssertEqual(enhance.reference, "AQAAAA==")

        let load = try Wire.decodeRequest(
            #"{"op":"load","path":"/models/localvqe-v1.3-4.8M-16ms.mlmodelc"}"#)
        XCTAssertEqual(load.op, .load)
        XCTAssertEqual(load.path, "/models/localvqe-v1.3-4.8M-16ms.mlmodelc")

        let open = try Wire.decodeRequest(#"{"id":5,"op":"stream_open","stream":"s1"}"#)
        XCTAssertEqual(open.op, .streamOpen)
        XCTAssertEqual(open.stream, "s1")
    }

    func testUnknownOpThrows() {
        XCTAssertThrowsError(try Wire.decodeRequest(#"{"id":1,"op":"transcribe"}"#)) { error in
            XCTAssertEqual(error as? WireError, .unknownOp("transcribe"))
        }
    }

    func testMalformedRequestsThrow() {
        XCTAssertThrowsError(try Wire.decodeRequest("not json"))
        XCTAssertThrowsError(try Wire.decodeRequest(#"["op":"ping"]"#))
        XCTAssertThrowsError(try Wire.decodeRequest(#"{"id":1}"#))
        XCTAssertThrowsError(try Wire.decodeRequest(#"{"id":-1,"op":"ping"}"#))
        XCTAssertThrowsError(try Wire.decodeRequest(#"{"id":1.5,"op":"ping"}"#))
        XCTAssertThrowsError(try Wire.decodeRequest(#"{"id":true,"op":"ping"}"#))
        XCTAssertThrowsError(try Wire.decodeRequest(#"{"op":"ping","stream":42}"#))
    }

    func testMissingOrNullIdDecodesAsNil() throws {
        let missing = try Wire.decodeRequest(#"{"op":"ping"}"#)
        XCTAssertNil(missing.id)
        let explicitNull = try Wire.decodeRequest(#"{"id":null,"op":"ping"}"#)
        XCTAssertNil(explicitNull.id)
    }

    func testReplyAndFailureAreSingleLineJSON() {
        XCTAssertEqual(
            Wire.reply(id: 7, ok: ["pong": true]),
            #"{"id":7,"ok":{"pong":true}}"#)
        XCTAssertEqual(
            Wire.reply(id: nil, ok: ["engine": NSNull(), "loaded": true, "streams": 0]),
            #"{"id":null,"ok":{"engine":null,"loaded":true,"streams":0}}"#)
        XCTAssertEqual(
            Wire.failure(id: 3, message: "boom"),
            #"{"error":"boom","id":3}"#)
        XCTAssertEqual(
            Wire.failure(id: nil, message: "boom"),
            #"{"error":"boom","id":null}"#)
        for line in [
            Wire.reply(id: 7, ok: ["pong": true]),
            Wire.failure(id: nil, message: "boom"),
        ] {
            XCTAssertFalse(line.contains("\n"), "reply must be a single line: \(line)")
        }
    }

    // MARK: - PCM codec

    func testPcmRoundTrip() throws {
        let samples: [Float] = [0, 0.5, -0.25, 1]
        let decoded = try PcmCodec.decode(PcmCodec.encode(samples))
        XCTAssertEqual(decoded, samples)
        XCTAssertEqual(
            PcmCodec.encode([]), "", "encoding no samples must produce an empty string")
        XCTAssertEqual(try PcmCodec.decode(""), [])
    }

    func testPcmDecodeRejectsNonMultipleOfFourLength() {
        // base64 of exactly 5 bytes.
        let base64 = Data([0x00, 0x00, 0x00, 0x00, 0x00]).base64EncodedString()
        XCTAssertThrowsError(try PcmCodec.decode(base64)) { error in
            XCTAssertEqual(error as? PcmCodecError, .invalidLength(5))
        }
    }

    func testPcmDecodeRejectsInvalidBase64() {
        XCTAssertThrowsError(try PcmCodec.decode("not base64!!!")) { error in
            XCTAssertEqual(error as? PcmCodecError, .invalidBase64)
        }
    }

    func testPcmDecodeRejectsNonFiniteSamples() {
        XCTAssertThrowsError(try PcmCodec.decode(PcmCodec.encode([Float.nan]))) { error in
            XCTAssertEqual(error as? PcmCodecError, .nonFiniteSample)
        }
        XCTAssertThrowsError(try PcmCodec.decode(PcmCodec.encode([Float.infinity]))) { error in
            XCTAssertEqual(error as? PcmCodecError, .nonFiniteSample)
        }
    }
}
