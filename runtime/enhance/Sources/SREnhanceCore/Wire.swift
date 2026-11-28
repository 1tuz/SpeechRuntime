import Foundation

/// Operations understood by `sr-enhance`.
public enum Op: String, Decodable, Sendable {
    case ping
    case load
    case enhance
    case streamOpen = "stream_open"
    case streamAudio = "stream_audio"
    case streamFlush = "stream_flush"
    case streamClose = "stream_close"
    case unload
    case stats
}

/// One request line. All fields except `op` are optional; each operation
/// decides which fields it requires.
public struct Request: Decodable, Sendable {
    public let id: UInt64?
    public let op: Op
    public let path: String?
    public let pcm: String?
    public let reference: String?
    public let stream: String?

    public init(id: UInt64?, op: Op, path: String?, pcm: String?, reference: String?, stream: String?) {
        self.id = id
        self.op = op
        self.path = path
        self.pcm = pcm
        self.reference = reference
        self.stream = stream
    }
}

public enum WireError: Error, Equatable, CustomStringConvertible {
    case invalidRequest(String)
    case unknownOp(String)

    public var description: String {
        switch self {
        case .invalidRequest(let message):
            return message
        case .unknownOp(let op):
            return "unknown op '\(op)'"
        }
    }
}

/// One-line JSON protocol helpers for the `sr-enhance` sidecar.
///
/// Requests arrive as one JSON object per line on stdin. Replies are one
/// JSON object per line on the protocol channel, without a trailing
/// newline: `{"id":N,"ok":{…}}` on success, `{"id":N,"error":"…"}` on
/// failure, with `"id":null` when the request carried no usable id. Numbers
/// are Int/Double; absent values are NSNull.
public enum Wire {

    public static func decodeRequest(_ line: String) throws -> Request {
        guard let data = line.data(using: .utf8) else {
            throw WireError.invalidRequest("request line is not valid UTF-8")
        }
        let json: Any
        do {
            json = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw WireError.invalidRequest("request is not valid JSON")
        }
        guard let object = json as? [String: Any] else {
            throw WireError.invalidRequest("request must be a JSON object")
        }
        guard let rawOp = object["op"] as? String else {
            throw WireError.invalidRequest("request is missing the 'op' field")
        }
        guard let op = Op(rawValue: rawOp) else {
            throw WireError.unknownOp(rawOp)
        }
        return Request(
            id: try decodeId(object),
            op: op,
            path: try optionalString(object, field: "path"),
            pcm: try optionalString(object, field: "pcm"),
            reference: try optionalString(object, field: "reference"),
            stream: try optionalString(object, field: "stream"))
    }

    /// Success reply line (no trailing newline).
    public static func reply(id: UInt64?, ok: [String: Any]) -> String {
        serialize(["id": idValue(id), "ok": ok])
    }

    /// Failure reply line (no trailing newline).
    public static func failure(id: UInt64?, message: String) -> String {
        serialize(["id": idValue(id), "error": message])
    }

    // MARK: - Internals

    private static func serialize(_ object: [String: Any]) -> String {
        // `.sortedKeys` keeps replies deterministic; the format still emits a
        // single line because JSONSerialization escapes control characters.
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private static func idValue(_ id: UInt64?) -> Any {
        id.map { NSNumber(value: $0) } ?? NSNull()
    }

    private static func decodeId(_ object: [String: Any]) throws -> UInt64? {
        guard let value = object["id"], !(value is NSNull) else { return nil }
        guard let number = value as? NSNumber else {
            throw WireError.invalidRequest("field 'id' must be a non-negative integer")
        }
        // JSON `true`/`false` also arrive as NSNumber; reject them so an id
        // can never silently become 1/0.
        if CFGetTypeID(number) == CFBooleanGetTypeID() {
            throw WireError.invalidRequest("field 'id' must be a non-negative integer")
        }
        guard let id = number as? UInt64 else {
            throw WireError.invalidRequest("field 'id' must be a non-negative integer")
        }
        return id
    }

    private static func optionalString(_ object: [String: Any], field: String) throws -> String? {
        guard let value = object[field] else { return nil }
        if value is NSNull {
            return nil
        }
        guard let string = value as? String else {
            throw WireError.invalidRequest("field '\(field)' must be a string")
        }
        return string
    }
}
