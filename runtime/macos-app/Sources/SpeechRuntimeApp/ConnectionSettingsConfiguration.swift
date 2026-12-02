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
        protocolProfiles: [String: [String: [String: Any]]]? = nil,
        deferUntilNextStart: Bool
    ) throws -> [String: Any] {
        let previousServer = deferUntilNextStart
            ? (original["pendingServer"] as? [String: Any] ?? original["server"] as? [String: Any])
            : (original["server"] as? [String: Any])
        let storedProfiles = protocolProfiles
            ?? (previousServer?["profiles"] as? [String: [String: [String: Any]]])
            ?? [:]
        let typedProfiles = try validatedProfiles(storedProfiles)
        try RuntimeConfig.validateServerSettings(
            bindAddress: bindAddress,
            port: Int(port),
            basePath: basePath,
            corsAllowedOrigins: corsAllowedOrigins,
            routeAliases: routeAliases,
            protocolProfiles: typedProfiles
        )

        var result = original
        var server = previousServer ?? [:]
        server["bindAddress"] = bindAddress
        server["port"] = Int(port)
        server["basePath"] = basePath
        server["cors"] = ["allowedOrigins": corsAllowedOrigins]
        server["routes"] = routeAliases
        server["profiles"] = storedProfiles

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
        let rawProfiles: [String: [String: [String: Any]]]
        if let configured = pending["profiles"] {
            guard let parsed = configured as? [String: [String: [String: Any]]] else {
                throw RuntimeError.message("server.profiles must be a JSON object of profiles and route mappings")
            }
            rawProfiles = parsed
        } else {
            rawProfiles = [:]
        }
        let typedProfiles = try validatedProfiles(rawProfiles)
        try RuntimeConfig.validateServerSettings(
            bindAddress: pending["bindAddress"] as? String ?? "127.0.0.1",
            port: (pending["port"] as? NSNumber)?.intValue ?? 8477,
            basePath: pending["basePath"] as? String ?? "",
            corsAllowedOrigins: ((pending["cors"] as? [String: Any])?["allowedOrigins"] as? [String]) ?? [],
            routeAliases: pending["routes"] as? [String: String] ?? [:],
            protocolProfiles: typedProfiles
        )

        var result = original
        result["server"] = pending
        result["port"] = (pending["port"] as? NSNumber)?.intValue ?? 8477
        result["pendingServer"] = nil
        return result
    }

    private static func validatedProfiles(
        _ profiles: [String: [String: [String: Any]]]
    ) throws -> [String: [String: APIProtocolRoute]] {
        var result: [String: [String: APIProtocolRoute]] = [:]
        for (profileName, routes) in profiles {
            guard ["native", "openai"].contains(profileName) else {
                throw RuntimeError.message("server.profiles only supports native and openai")
            }
            var converted: [String: APIProtocolRoute] = [:]
            for (routeKey, value) in routes {
                guard Set(value.keys).isSubset(of: ["target", "requestFields", "responseFields"]),
                      let target = value["target"] as? String else {
                    throw RuntimeError.message("profile route must contain target and only supported mapping keys")
                }
                let requestFields: [String: String]
                if let raw = value["requestFields"] {
                    guard let fields = raw as? [String: String] else {
                        throw RuntimeError.message("profile requestFields must be a JSON string map")
                    }
                    requestFields = fields
                } else {
                    requestFields = [:]
                }
                let responseFields: [String: String]
                if let raw = value["responseFields"] {
                    guard let fields = raw as? [String: String] else {
                        throw RuntimeError.message("profile responseFields must be a JSON string map")
                    }
                    responseFields = fields
                } else {
                    responseFields = [:]
                }
                converted[routeKey] = APIProtocolRoute(
                    target: target,
                    requestFields: requestFields,
                    responseFields: responseFields
                )
            }
            result[profileName] = converted
        }
        return result
    }
}
#endif
