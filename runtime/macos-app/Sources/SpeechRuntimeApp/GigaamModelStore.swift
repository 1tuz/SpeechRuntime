#if os(macOS)
import CryptoKit
import Darwin
import Foundation
import RuntimeUIModel

/// Installs imported or integrity-checked downloaded GGUF weights.
@MainActor
final class GigaamModelStore {
    struct Receipt: Codable {
        let model: String
        let architecture: String
        let source: String
        let sha256: String
        let size: Int64
        let modification: Double
    }

    /// Classification of what is on disk. The published Q8 asset is identified
    /// by its pinned size plus a Q8_0 tensor histogram; a legacy install is
    /// anything else (typically the earlier F16 e2e export) and no longer
    /// passes verification.
    enum InstalledKind: Equatable {
        case publishedQ8
        case legacyNonQ8(size: Int64, quantization: GGUFQuantization)
        case none
    }

    private var kindCache: (size: Int64, modification: Double, kind: InstalledKind)?

    var isInstalled: Bool { ModelStore.entryExists(AppPaths.gigaamModel.path) }
    var isPublishedQ8: Bool { installedKind == .publishedQ8 }
    var isVerifiedInstalled: Bool { (try? validReceipt()) == true && installedKind == .publishedQ8 }

    /// Cheap enough for SwiftUI callers: file attributes first, the GGUF header
    /// only on (size, modificationDate) change, result cached in between.
    var installedKind: InstalledKind {
        guard isInstalled,
              let attributes = try? FileManager.default.attributesOfItem(atPath: AppPaths.gigaamModel.path),
              let size = (attributes[.size] as? NSNumber)?.int64Value,
              let modification = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 else { return .none }
        if let cached = kindCache, cached.size == size, cached.modification == modification { return cached.kind }
        let quantization = (try? GGUFHeader.read(at: AppPaths.gigaamModel))?.quantization ?? .unknown
        let kind = Self.kind(size: size, quantization: quantization)
        kindCache = (size, modification, kind)
        return kind
    }

    /// Pure classification so tests can pin the F16-to-Q8 boundary.
    nonisolated static func kind(size: Int64, quantization: GGUFQuantization) -> InstalledKind {
        size == GigaamModelSpec.expectedBytes && quantization == .q8_0
            ? .publishedQ8
            : .legacyNonQ8(size: size, quantization: quantization)
    }

    /// Replaces a non-Q8 install with the published Q8 asset. Downloads and fully
    /// verifies the new file beside the old one, and only then swaps them; the
    /// previous file is kept until the swap succeeds. Requires a stopped service.
    func upgradeToPublishedQ8(progress: @escaping @Sendable (Double?) -> Void) async throws {
        try AppPaths.createDirectories()
        guard installedKind != .none else { throw AppFailure(L("asr.gigaam.update.notInstalled")) }
        guard installedKind != .publishedQ8 else { throw AppFailure(L("asr.gigaam.update.alreadyQ8")) }
        let temporary = AppPaths.modelDirectory.appendingPathComponent(UUID().uuidString + ".download")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let downloader = ModelDownload(destination: temporary, expectedBytes: GigaamModelSpec.expectedBytes, progress: progress)
        try await downloader.fetch(GigaamModelSpec.downloadURL)
        try Task.checkCancellation()
        progress(nil)
        try await importModel(from: temporary, requirePublishedAsset: true, replacingExisting: true)
    }

    func downloadModel(progress: @escaping @Sendable (Double?) -> Void) async throws {
        try AppPaths.createDirectories()
        guard !isInstalled else { throw AppFailure(L("asr.error.alreadyInstalled")) }
        let temporary = AppPaths.modelDirectory.appendingPathComponent(UUID().uuidString + ".download")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let downloader = ModelDownload(destination: temporary, expectedBytes: GigaamModelSpec.expectedBytes, progress: progress)
        try await downloader.fetch(GigaamModelSpec.downloadURL)
        try Task.checkCancellation()
        progress(nil)
        try await importModel(from: temporary, requirePublishedAsset: true)
    }

    func importModel(from source: URL, requirePublishedAsset: Bool = false, replacingExisting: Bool = false) async throws {
        guard try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw AppFailure(L("asr.error.import"))
        }
        try AppPaths.createDirectories()
        if !replacingExisting {
            guard !isInstalled else { throw AppFailure(L("asr.error.alreadyInstalled")) }
        }
        let helper = AppPaths.executable("sr-model-inspect")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw AppFailure(L("error.bundle") + " sr-model-inspect")
        }
        let temporary = AppPaths.modelDirectory.appendingPathComponent(UUID().uuidString + ".gguf")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let copied = try await Self.copyAndHash(source: source, destination: temporary)
        try Task.checkCancellation()
        if requirePublishedAsset && !GigaamModelSpec.matchesPublishedAsset(size: copied.size, sha256: copied.hash) {
            throw AppFailure(L("error.integrity"))
        }
        if replacingExisting {
            // A replacement must also have the published quantization shape,
            // not merely the right size and hash.
            guard (try? GGUFHeader.read(at: temporary))?.quantization == .q8_0 else {
                throw AppFailure(L("error.integrity"))
            }
        }
        let result = try await Command.run(helper, [temporary.path], timeout: 600)
        try Task.checkCancellation()
        guard result.status == 0,
              let line = result.output.split(separator: "\n").last(where: { $0.hasPrefix("{") }),
              let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              json["architecture"] as? String == GigaamModelSpec.architecture,
              json["model_id"] as? String == GigaamModelSpec.id,
              json["validated"] as? Bool == true else {
            throw AppFailure(L("asr.error.import") + "\n" + result.output)
        }
        let receiptSource = requirePublishedAsset ? "published-q8-native-validated" : "local-native-validated"
        if replacingExisting {
            // The previous weights stay on disk until the new file and its
            // receipt are in place; any failure moves the old file back, so the
            // machine is never left without a model.
            let previous = AppPaths.modelDirectory.appendingPathComponent(
                GigaamModelSpec.filename + ".previous-" + UUID().uuidString)
            try FileManager.default.moveItem(at: AppPaths.gigaamModel, to: previous)
            do {
                try FileManager.default.moveItem(at: temporary, to: AppPaths.gigaamModel)
            } catch {
                try? FileManager.default.moveItem(at: previous, to: AppPaths.gigaamModel)
                throw error
            }
            do {
                try writeReceipt(source: receiptSource, sha256: copied.hash, size: copied.size)
                try? FileManager.default.removeItem(at: previous)
            } catch {
                // Put the previous weights back first; only then drop the new file
                // that failed to receive its receipt, so a failed removal can
                // never leave the old model stranded under its .previous name.
                let failure = error
                if FileManager.default.fileExists(atPath: previous.path) {
                    try? FileManager.default.removeItem(at: AppPaths.gigaamModel)
                    try? FileManager.default.moveItem(at: previous, to: AppPaths.gigaamModel)
                } else {
                    try? FileManager.default.removeItem(at: AppPaths.gigaamModel)
                }
                throw failure
            }
        } else {
            // Both paths are in the same directory. A failed validation/cancellation
            // never publishes a weight; an existing model is never overwritten.
            try FileManager.default.moveItem(at: temporary, to: AppPaths.gigaamModel)
            do {
                try writeReceipt(source: receiptSource, sha256: copied.hash, size: copied.size)
            } catch {
                try? FileManager.default.removeItem(at: AppPaths.gigaamModel)
                throw error
            }
        }
    }

    /// Writes the private receipt for the freshly installed model file.
    private func writeReceipt(source: String, sha256: String, size: Int64) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: AppPaths.gigaamModel.path)
        guard let modified = attributes[.modificationDate] as? Date else {
            throw AppFailure(L("error.integrity"))
        }
        let receipt = Receipt(model: GigaamModelSpec.id, architecture: GigaamModelSpec.architecture,
            source: source, sha256: sha256, size: size, modification: modified.timeIntervalSince1970)
        try AppPaths.writePrivate(JSONEncoder().encode(receipt), to: AppPaths.gigaamReceipt)
    }

    func prepare() async throws {
        guard isVerifiedInstalled else { throw AppFailure(L("asr.unverified")) }
        let helper = AppPaths.executable("sr-model-prepare")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw AppFailure(L("error.bundle") + " sr-model-prepare")
        }
        let result = try await Command.run(helper, [AppPaths.gigaamModel.path], timeout: 600)
        try Task.checkCancellation()
        guard result.status == 0 else { throw AppFailure(L("error.prepare") + "\n" + result.output) }
    }

    /// Requires a stopped daemon. Never removes shared HF files or another
    /// model's ANE cache. Preflight prevents recursive directory deletion.
    func removeInstalled() throws {
        let files = [AppPaths.gigaamReceipt, AppPaths.gigaamModel]
        for file in files {
            var info = stat()
            if lstat(file.path, &info) != 0 {
                if errno == ENOENT { continue }
                throw AppFailure(L("asr.error.remove"))
            }
            let kind = info.st_mode & mode_t(S_IFMT)
            guard kind == mode_t(S_IFREG) || kind == mode_t(S_IFLNK) else {
                throw AppFailure(L("asr.error.remove"))
            }
        }
        for file in files where ModelStore.entryExists(file.path) {
            try FileManager.default.removeItem(at: file)
        }
    }

    private func validReceipt() throws -> Bool {
        guard let data = try? Data(contentsOf: AppPaths.gigaamReceipt),
              let receipt = try? JSONDecoder().decode(Receipt.self, from: data), isInstalled else { return false }
        var info = stat()
        guard lstat(AppPaths.gigaamModel.path, &info) == 0,
              info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return false }
        let attributes = try FileManager.default.attributesOfItem(atPath: AppPaths.gigaamModel.path)
        // Only the pinned published Q8 asset counts as verified. The old
        // "local-native-validated" acceptance let any file (for example an F16
        // export) pass as ready; such installs now surface as legacyNonQ8 with
        // an explicit upgrade path instead.
        return receipt.model == GigaamModelSpec.id && receipt.architecture == GigaamModelSpec.architecture &&
            receipt.source == "published-q8-native-validated" &&
            GigaamModelSpec.matchesPublishedAsset(size: receipt.size, sha256: receipt.sha256) &&
            receipt.sha256.count == 64 && receipt.sha256.allSatisfy({ $0.isHexDigit }) && receipt.size > 0 &&
            receipt.size == (attributes[.size] as? NSNumber)?.int64Value &&
            receipt.modification == (attributes[.modificationDate] as? Date)?.timeIntervalSince1970
    }

    private static func copyAndHash(source: URL, destination: URL) async throws -> (hash: String, size: Int64) {
        let task = Task.detached(priority: .utility) {
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            guard FileManager.default.createFile(atPath: destination.path, contents: nil,
                                                  attributes: [.posixPermissions: 0o600]) else {
                throw AppFailure(L("asr.error.import"))
            }
            let output = try FileHandle(forWritingTo: destination)
            defer { try? output.close() }
            var digest = SHA256()
            var size: Int64 = 0
            while true {
                try Task.checkCancellation()
                let bytes = try autoreleasepool { try input.read(upToCount: 1 << 20) ?? Data() }
                if bytes.isEmpty { break }
                try output.write(contentsOf: bytes)
                digest.update(data: bytes)
                size += Int64(bytes.count)
            }
            try output.synchronize()
            return (hash: digest.finalize().map { String(format: "%02x", $0) }.joined(), size: size)
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}
#endif
