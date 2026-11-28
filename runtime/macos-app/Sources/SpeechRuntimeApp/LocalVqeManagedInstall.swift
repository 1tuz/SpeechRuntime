#if os(macOS)
import CryptoKit
import Darwin
import Foundation
import RuntimeUIModel

/// Managed, opt-in install of the optional LocalVQE enhancement engine:
/// one pinned four-file Core ML bundle under a canonical directory.
///
/// Lifecycle contract (shared with the daemon):
/// - canonical install: `<support>/OptionalModels/local-vqe/localvqe-v1.3-4.8M-16ms.mlmodelc/…`
/// - sibling lock file: `<support>/OptionalModels/local-vqe.lock`
/// - only publication and removal hold `flock(LOCK_EX | LOCK_NB)` on the lock
///   file; the daemon holds the same lock while the bundle is loaded, so a
///   complete install is never deleted mid-run. Network downloads and
///   verification run WITHOUT the lock.
/// - the lock file is opened once with `open(O_CREAT|O_CLOEXEC|O_NOFOLLOW, 0600)`
///   and never atomically replaced, so app and daemon always share one inode.
/// - downloads happen in a private staging directory; permissions are final
///   before publication, and only a fully verified bundle is published by one
///   atomic rename.
///
/// Never bundled, never fetched at startup, never touched by dictation flows.
enum LocalVqeManagedInstall {
    enum InstallError: LocalizedError, Equatable {
        case lockHeld
        var errorDescription: String? {
            switch self {
            case .lockHeld: return L("optional.local-vqe.error.busy")
            }
        }
    }

    static let root = AppPaths.support.appendingPathComponent("OptionalModels", isDirectory: true)
    static var installDirectory: URL { root.appendingPathComponent(LocalVqeSpec.directoryName, isDirectory: true) }
    static var lockFile: URL { root.appendingPathComponent(LocalVqeSpec.lockFileName) }
    static var bundle: URL { installDirectory.appendingPathComponent(LocalVqeSpec.bundleName, isDirectory: true) }

    /// An install is complete only when the bundle directory contains exactly
    /// the pinned files (no extras, recursively) and each hash-matches its pin.
    /// One detached task: no async `&&` chain.
    static func isComplete() async -> Bool {
        // Read-only probe: no directories are created and no lock is taken.

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: bundle.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return false }
        return ((try? await verifyBundle()) == true)
    }

    private static func verifyBundle() async throws -> Bool {
        try await Task.detached(priority: .utility) {
            try Self.bundleMatches(bundle)
        }.value
    }

    /// Full opt-in install. All network/verification work happens unlocked in a
    /// private staging directory; the lock is taken only around publication.
    static func install(progress: @escaping @Sendable (Double?) -> Void) async throws {
        guard LocalVqeSpec.isPinned else { throw AppFailure(L("optional.error.integrity")) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // Private staging directory; nothing partial is ever visible at the
        // canonical path, so a crash mid-install leaves the previous state.
        let staging = root.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        do {
            // 1. bundle files: download in manifest order, verifying each one
            //    against its pinned size and SHA-256 right after its download.
            //    Progress is weighted by each file's share of the total bytes.
            let stagedBundle = staging.appendingPathComponent(LocalVqeSpec.bundleName, isDirectory: true)
            var doneBytes: Int64 = 0
            for file in LocalVqeSpec.files {
                let base = Double(doneBytes) / Double(LocalVqeSpec.totalBytes)
                let share = Double(file.bytes) / Double(LocalVqeSpec.totalBytes)
                let target = stagedBundle.appendingPathComponent(file.path)
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let downloader = ModelDownload(destination: target, expectedBytes: file.bytes) { fraction in
                    progress(fraction.map { base + $0 * share })
                }
                try await downloader.fetch(LocalVqeSpec.fileURL(for: file))
                try Task.checkCancellation()
                guard try await NemotronManagedInstall.verifySHA256(target, bytes: file.bytes, sha256: file.sha256) else {
                    throw AppFailure(L("optional.error.integrity"))
                }
                doneBytes += file.bytes
            }
            // 2. final permissions BEFORE publication: a published install is
            //    always complete and correctly permissioned.
            try finalizePermissions(stagedBundle)
            // 3. final cancellation gate, then publish under the shared lock
            try Task.checkCancellation()
            progress(0.97)
            try publish(from: stagedBundle)
            try? FileManager.default.removeItem(at: staging)
            progress(1)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    /// Replace the canonical bundle with the staged one in one rename, while
    /// holding the shared flock. The previous bundle (if any) is swapped aside
    /// first so a failure can restore it; the rename is the atomic publication.
    private static func publish(from stagedBundle: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: installDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let lock = try ExclusiveLock(path: lockFile.path)
        guard try lock.tryLock() else { throw InstallError.lockHeld }
        defer { lock.unlock() }
        let previous = root.appendingPathComponent(".previous-\(UUID().uuidString)", isDirectory: true)
        if FileManager.default.fileExists(atPath: bundle.path) {
            try FileManager.default.moveItem(at: bundle, to: previous)
        }
        do {
            try FileManager.default.moveItem(at: stagedBundle, to: bundle)
            try? FileManager.default.removeItem(at: previous)
        } catch {
            if FileManager.default.fileExists(atPath: previous.path) {
                try? FileManager.default.moveItem(at: previous, to: bundle)
            }
            throw error
        }
    }

    /// Remove the managed install under the shared flock. Refuses while the
    /// daemon holds the lock (LOCK_NB fails) so a loaded enhancement bundle
    /// keeps its files. Filesystem errors are surfaced, not hidden.
    static func remove() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let lock = try ExclusiveLock(path: lockFile.path)
        guard try lock.tryLock() else { throw InstallError.lockHeld }
        defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: installDirectory.path) else { return }
        try FileManager.default.removeItem(at: installDirectory)
    }

    /// The bundle must contain exactly the pinned files and the directories
    /// they imply — no extras, no symlinks, recursively — each matching its pin.
    private static func bundleMatches(_ directory: URL) throws -> Bool {
        let base = directory.path
        var files: Set<String> = []
        var directories: Set<String> = []
        guard let enumerator = FileManager.default.enumerator(at: directory,
                                                              includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey]) else {
            return false
        }
        for case let item as URL in enumerator {
            let resource = try item.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
            let relative = String(item.path.dropFirst(base.count + 1))
            if resource.isRegularFile == true {
                files.insert(relative)
            } else if resource.isDirectory == true {
                directories.insert(relative)
            } else {
                return false
            }
        }
        let expectedFiles = Set(LocalVqeSpec.files.map { $0.path })
        let expectedDirectories = Set(LocalVqeSpec.files.compactMap { file -> String? in
            let parent = (file.path as NSString).deletingLastPathComponent
            return parent.isEmpty ? nil : parent
        })
        guard files == expectedFiles, directories == expectedDirectories else { return false }
        return try LocalVqeSpec.files.allSatisfy { file in
            try NemotronManagedInstall.fileMatches(directory.appendingPathComponent(file.path),
                                                   bytes: file.bytes, sha256: file.sha256)
        }
    }

    /// 0o600 on files and 0o700 on directories for the whole staged bundle.
    private static func finalizePermissions(_ stagedBundle: URL) throws {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: stagedBundle.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw AppFailure(L("optional.error.integrity"))
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stagedBundle.path)
        guard let enumerator = fm.enumerator(at: stagedBundle,
                                             includingPropertiesForKeys: [.isDirectoryKey]) else {
            throw AppFailure(L("optional.error.integrity"))
        }
        for case let item as URL in enumerator {
            let isDirectory = try item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            try fm.setAttributes([.posixPermissions: isDirectory ? 0o700 : 0o600], ofItemAtPath: item.path)
        }
    }
}
#endif
