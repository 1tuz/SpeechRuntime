#if os(macOS)
import AppKit
import Darwin
import Foundation
import RuntimeUIModel

/// Installed apps must not use SwiftPM's build-directory resource accessor.
enum AppResources {
    static func bundle(for app: Bundle = .main) -> Bundle? {
        guard app.bundleURL.pathExtension == "app" else { return Bundle.module }
        return app.resourceURL.flatMap {
            Bundle(url: $0.appendingPathComponent("SpeechRuntimeMenu_SpeechRuntimeApp.bundle"))
        }
    }
}

private enum Localization {
    static let container: Bundle? = AppResources.bundle(for: .main)
    /// Cached per-language bundle. Rebuilt when "appLanguage" changes so new L() calls
    /// immediately reflect the user's choice. NotificationCenter drives the invalidation.
    private static let lock = NSLock()
    private static var cachedLanguage: AppLanguage?
    private static var cachedBundle: Bundle?
    static func bundle(for language: AppLanguage) -> Bundle {
        lock.lock(); defer { lock.unlock() }
        let lproj = language.lprojName(preferredLanguages: preferredLanguages)
        // The localization-specific path must point at the .lproj DIRECTORY: a
        // .strings file is not a loadable bundle, Bundle(path:) on it returns nil
        // and the old code silently fell back to the container bundle, which
        // resolves through the process-wide AppleLanguages lookup and ignores
        // the in-app preference. That is why switching language did nothing.
        if let stringsPath = container?.path(forResource: "Localizable", ofType: "strings",
                                             inDirectory: nil, forLocalization: lproj) {
            let lprojPath = (stringsPath as NSString).deletingLastPathComponent
            if let bundle = Bundle(path: lprojPath) {
                cachedLanguage = language; cachedBundle = bundle
                return bundle
            }
        }
        // Absent resource bundle: keep localizable lookups live against the
        // app bundle so L() returns the raw key instead of crashing.
        let fallback = container ?? Bundle.main
        cachedLanguage = language; cachedBundle = fallback
        return fallback
    }
    private static var preferredLanguages: [String] {
        // "system" means follow the OS, not an AppleLanguages override that a user
        // may have set in `defaults` for other apps; keep the lookup to locale data.
        (Locale.preferredLanguages as [String])
    }
}
func L(_ key: String) -> String {
    NSLocalizedString(key, bundle: Localization.bundle(for: .storedValue()), comment: "")
}

extension Notification.Name {
    /// Posted after "appLanguage" changes so cached localization strings rebuild.
    static let appLanguageChanged = Notification.Name("AppLanguageChanged")
}

struct AppFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum AppPaths {
    static let support = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/SpeechRuntime", isDirectory: true)
    static let modelDirectory = support.appendingPathComponent("Models", isDirectory: true)
    static let model = modelDirectory.appendingPathComponent(ModelSpec.filename)
    static let gigaamModel = modelDirectory.appendingPathComponent(GigaamModelSpec.filename)
    static let tinyASRDirectory = modelDirectory.appendingPathComponent(TinyASRSpec.id, isDirectory: true)
    static let tinyASRModel = tinyASRDirectory.appendingPathComponent(TinyASRSpec.filename)
    static var tinyASRInstalled: Bool {
        let fm = FileManager.default
        let revision = try? String(contentsOf: tinyASRDirectory.appendingPathComponent("revision"), encoding: .utf8)
        return revision?.trimmingCharacters(in: .whitespacesAndNewlines) == TinyASRSpec.revision
            && fm.isExecutableFile(atPath: tinyASRDirectory.appendingPathComponent(TinyASRSpec.executable).path)
            && fm.fileExists(atPath: tinyASRModel.path)
            && fm.fileExists(atPath: tinyASRDirectory.appendingPathComponent(TinyASRSpec.vad).path)
    }
    static var tinyASRDiskBytes: Int64? {
        guard tinyASRInstalled else { return nil }
        let fm = FileManager.default
        let files = [TinyASRSpec.filename, TinyASRSpec.vad, TinyASRSpec.executable]
        return files.reduce(Int64.zero) { total, name in
            let attributes = try? fm.attributesOfItem(atPath: tinyASRDirectory.appendingPathComponent(name).path)
            return total + ((attributes?[.size] as? NSNumber)?.int64Value ?? 0)
        }
    }
    static let token = support.appendingPathComponent("token")
    // Do not overwrite a developer's existing config.json or models.json.
    static let config = support.appendingPathComponent("app-config.json")
    static let agent = support.appendingPathComponent("com.speechruntime.agent.plist")
    static let log = support.appendingPathComponent("daemon.log")
    static let receipt = support.appendingPathComponent("parakeet-receipt.json")
    static let gigaamReceipt = support.appendingPathComponent("gigaam-v4-q8-receipt.json")
    static let label = "com.speechruntime.agent"
    static var binaryDirectory: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS") }
    static func executable(_ name: String) -> URL { binaryDirectory.appendingPathComponent(name) }

    static func createDirectories() throws {
        for url in [support, modelDirectory] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
    }
    static func writePrivate(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    static func readConfiguration() throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: config.path) else { return [:] }
        guard let object = try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any] else {
            throw AppFailure(L("asr.error.config"))
        }
        if let models = object["models"], !(models is [String: [String: Any]]) {
            throw AppFailure(L("asr.error.config"))
        }
        return object
    }
    static var selectedModelID: String? {
        guard let object = try? readConfiguration() else { return nil }
        if object.keys.contains("defaultModel") { return object["defaultModel"] as? String }
        return ASRModelDescriptor.defaultID
    }
    static func modelBackend(_ model: String) -> String {
        if model == TinyASRSpec.id { return "cpu" }
        let models = (try? readConfiguration())?["models"] as? [String: [String: Any]]
        let backend = models?[model]?["backend"] as? String ?? ([ModelSpec.id, GigaamModelSpec.id].contains(model) ? "ane" : "gpu")
        return backend == "metal" ? "gpu" : backend
    }
    static func writeConfigObject(_ object: [String: Any]) throws {
        try createDirectories()
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try writePrivate(data, to: config)
    }
    static func writeConfiguration(idleSeconds: Int, includeParakeet: Bool) throws {
        let object = RuntimeFiles.mergingModelConfig(try readConfiguration(),
            parakeetPath: includeParakeet ? model.path : nil, idleSeconds: idleSeconds)
        try writeConfigObject(object)
    }
    static func registerGigaam(idleSeconds: Int) throws {
        let existing = try readConfiguration()
        var object = RuntimeFiles.mergingModelConfig(existing, parakeetPath: nil, idleSeconds: idleSeconds)
        var models = object["models"] as? [String: Any] ?? [:]
        var entry = models[GigaamModelSpec.id] as? [String: Any] ?? [:]
        entry["path"] = gigaamModel.path
        if entry["backend"] == nil { entry["backend"] = "ane" }
        if entry["languages"] == nil { entry["languages"] = ["ru"] }
        if entry["notes"] == nil {
            entry["notes"] = "GigaAM v4 E2E RNN-T Q8_0; MIT"
        }
        models[GigaamModelSpec.id] = entry
        object["models"] = models
        if !existing.keys.contains("defaultModel"),
           let preferred = defaultModelAfterGigaamInstall(nil) {
            object["defaultModel"] = preferred
        } else if let current = existing["defaultModel"] as? String,
                  let preferred = defaultModelAfterGigaamInstall(current) {
            object["defaultModel"] = preferred
        }
        try writeConfigObject(object)
    }
    static func registerTinyASR(idleSeconds: Int) throws {
        guard tinyASRInstalled else { throw AppFailure(L("asr.tinyasr.error.missing")) }
        var object = RuntimeFiles.mergingModelConfig(try readConfiguration(), parakeetPath: nil,
                                                    idleSeconds: idleSeconds)
        var entries = object["models"] as? [String: Any] ?? [:]
        entries[TinyASRSpec.id] = ["path": tinyASRModel.path, "backend": "cpu",
                                  "languages": ["ru", "en", "uk"], "notes": "tinyasr Zipformer2 INT4; optional GPL-3.0+ helper"]
        object["models"] = entries
        try writeConfigObject(object)
    }
    static func defaultModelAfterGigaamInstall(_ current: String?) -> String? {
        guard let current else { return ASRModelDescriptor.defaultID }
        if current == ModelSpec.id || current == "gigaam" { return ASRModelDescriptor.defaultID }
        return current
    }
    static func selectModel(_ model: String) throws {
        var object = try readConfiguration()
        guard let models = object["models"] as? [String: Any], models[model] != nil else {
            throw AppFailure(L("asr.notInstalled"))
        }
        object["defaultModel"] = model
        try writeConfigObject(object)
    }
    static func setBackend(_ backend: String, for model: String) throws {
        guard ["cpu", "gpu", "ane"].contains(backend), model != TinyASRSpec.id || backend == "cpu" else {
            throw AppFailure("Unsupported ASR backend")
        }
        var object = try readConfiguration()
        guard var models = object["models"] as? [String: [String: Any]], models[model] != nil else {
            throw AppFailure(L("asr.notInstalled"))
        }
        models[model]?["backend"] = backend
        object["models"] = models
        try writeConfigObject(object)
    }
    static func unregisterModel(_ model: String) throws {
        var object = try readConfiguration()
        var models = object["models"] as? [String: Any] ?? [:]
        models.removeValue(forKey: model)
        object["models"] = models
        if selectedModelID == model { object["defaultModel"] = NSNull() }
        try writeConfigObject(object)
    }
}

struct CommandResult: Sendable { let status: Int32; let output: String }

/// Owns only its child process. Cancellation never kills processes by name.
private final class ProcessTicket: @unchecked Sendable {
    private let lock = NSLock()
    private var child: Process?
    private var cancelled = false
    func start(_ process: Process) throws {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { throw CancellationError() }
        try process.run()
        child = process
    }
    func clear() { lock.lock(); child = nil; lock.unlock() }
    func cancel() {
        lock.lock(); cancelled = true; let process = child; lock.unlock()
        guard let process, process.isRunning else { return }
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
        }
    }
}

enum Command {
    static func run(_ executable: URL, _ arguments: [String], timeout: TimeInterval = 180) async throws -> CommandResult {
        let ticket = ProcessTicket()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    let child = Process()
                    let pipe = Pipe()
                    child.executableURL = executable
                    child.arguments = arguments
                    child.standardOutput = pipe
                    child.standardError = pipe
                    child.standardInput = FileHandle.nullDevice
                    let deadline = DispatchWorkItem { ticket.cancel() }
                    do {
                        try ticket.start(child)
                        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
                        var tail = Data()
                        while true {
                            let data = autoreleasepool { pipe.fileHandleForReading.availableData }
                            if data.isEmpty { break }
                            tail.append(data)
                            if tail.count > 16_384 { tail.removeFirst(tail.count - 16_384) }
                        }
                        child.waitUntilExit()
                        deadline.cancel()
                        ticket.clear()
                        continuation.resume(returning: CommandResult(status: child.terminationStatus,
                            output: String(decoding: tail, as: UTF8.self)))
                    } catch {
                        deadline.cancel(); ticket.clear()
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: { ticket.cancel() }
    }
}
#endif
