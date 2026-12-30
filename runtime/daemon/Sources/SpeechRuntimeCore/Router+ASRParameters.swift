import Foundation
import CoreFoundation

/// Keep the HTTP boundary in sync with worker/src/protocol.rs. Validate before
/// loading a model or reserving a stream, including multipart overrides.
enum ASRParameters {
    static func transcription(query: [String: String], fields: [String: String]) throws
        -> (priority: String, window: Int?) {
        let priority = query["priority"] ?? fields["priority"] ?? "batch"
        guard priority == "batch" || priority == "interactive" else {
            throw RuntimeError.message("priority must be batch or interactive")
        }
        guard let raw = query["window_ms"] ?? fields["window_ms"] else { return (priority, nil) }
        guard let value = UInt32(raw), value > 0 else {
            throw RuntimeError.message("window_ms must be a positive UInt32")
        }
        return (priority, Int(value))
    }

    static func stream(_ body: [String: Any]) throws -> [String: Any] {
        var config: [String: Any] = [:]
        if let raw = body["config"], !(raw is NSNull) {
            guard let object = raw as? [String: Any] else {
                throw RuntimeError.message("config must be an object")
            }
            config = object
        }
        for key in ["language", "source"] {
            if let value = body[key] { config[key] = value }
            if let value = config[key], !(value is NSNull), !(value is String) {
                throw RuntimeError.message("\(key) must be a string")
            }
        }
        for key in ["pre_roll_ms", "post_roll_ms", "min_silence_ms", "max_utterance_ms"] {
            guard let raw = config[key] else { continue }
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let value = UInt32(exactly: number.doubleValue),
                  key != "max_utterance_ms" || value > 0 else {
                throw RuntimeError.message("invalid duration in config.\(key)")
            }
            config[key] = value
        }
        for key in ["enter_threshold", "exit_threshold"] {
            guard let raw = config[key] else { continue }
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  (0...1).contains(number.doubleValue) else {
                throw RuntimeError.message("config.\(key) must be a probability in 0...1")
            }
        }
        if let raw = config["diarization"], !(raw is NSNull) {
            guard let options = raw as? [String: Any], options["model"] is String,
                  options["backend"] is String,
                  options["lock_path"] == nil || options["lock_path"] is String || options["lock_path"] is NSNull else {
                throw RuntimeError.message("invalid config.diarization")
            }
        }
        return config
    }
}
