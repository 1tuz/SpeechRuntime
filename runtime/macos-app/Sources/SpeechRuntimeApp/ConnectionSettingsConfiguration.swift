#if os(macOS)
import Foundation
import SpeechRuntimeCore

/// Pure transformations for listener settings. The caller validates and
/// constructs a complete replacement before writing the config atomically.
enum ConnectionSettingsConfiguration {
    static func updating(
        _ original: [String: Any],
        bindAddress: String,
        port: UInt16,
        basePath: String,
        corsAllowedOrigins: [String],
        routeAliases: [String: String],
        deferUntilNextStart: Bool
    ) throws -> [String: Any] {
        try RuntimeConfig.validateServerSettings(
            bindAddress: bindAddress,
            port: Int(port),
            basePath: basePath,
            corsAllowedOrigins: corsAllowedOrigins,
            routeAliases: routeAliases
        )

        var result = original
        let previousServer = deferUntilNextStart
            ? (original["pendingServer"] as? [String: Any] ?? original["server"] as? [String: Any])
            : (original["server"] as? [String: Any])
        var server = previousServer ?? [:]
        server["bindAddress"] = bindAddress
        server["port"] = Int(port)
        server["basePath"] = basePath
        server["cors"] = ["allowedOrigins": corsAllowedOrigins]
        server["routes"] = routeAliases

        if deferUntilNextStart {
            result["pendingServer"] = server
        } else {
            result["server"] = server
            result["pendingServer"] = nil
            // Keep the legacy key in sync for older daemons.
            result["port"] = Int(port)
        }
        return result
    }

    static func promotingPending(_ original: [String: Any]) throws -> [String: Any] {
        guard let pending = original["pendingServer"] as? [String: Any] else { return original }
        try RuntimeConfig.validateServerSettings(
            bindAddress: pending["bindAddress"] as? String ?? "127.0.0.1",
            port: (pending["port"] as? NSNumber)?.intValue ?? 8477,
            basePath: pending["basePath"] as? String ?? "",
            corsAllowedOrigins: ((pending["cors"] as? [String: Any])?["allowedOrigins"] as? [String]) ?? [],
            routeAliases: pending["routes"] as? [String: String] ?? [:]
        )

        var result = original
        result["server"] = pending
        result["port"] = (pending["port"] as? NSNumber)?.intValue ?? 8477
        result["pendingServer"] = nil
        return result
    }
}
#endif
