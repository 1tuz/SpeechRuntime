#if os(macOS)
import CryptoKit
import Darwin
import Foundation
import RuntimeUIModel

/// First-class install of the optional tinyasr EN/RU/UK model: downloads the
/// pinned recognizer/VAD blobs from the pinned upstream commit, the GPL-3.0+
/// `sr-tinyasr` helper archive from this project's GitHub releases (built and
/// attached by the `tinyasr-helper` CI job), verifies everything against the
/// pins in `TinyASRSpec`, validates the staged helper with `--check`, then
/// publishes one complete directory at `Models/tinyasr-en-ru-uk`.
///
/// Failure contract: any error deletes the private staging directory and
/// leaves the previous install state untouched; a partial install is never
/// visible at the canonical path. Cancellation owns and terminates its child
/// processes; nothing leaks past an aborted download.
@MainActor
final class TinyAsrModelStore {
    private static let helperPolicy = "ru-en-v1"
    private static let helperPolicyFile = "helper-policy"
    /// Fallback span for the helper archive when the release asset carries no
    /// size; only affects progress distribution, never verification.
    private static let helperSizeEstimate: Int64 = 8_000_000

    func install(progress: @escaping @Sendable (Double?) -> Void) async throws {
        try AppPaths.createDirectories()
        guard !AppPaths.tinyASRInstalled,
              !ModelStore.entryExists(AppPaths.tinyASRDirectory.path) else {
            throw AppFailure(L("asr.tinyasr.error.exists"))
        }
        let release = try await Self.helperRelease(currentVersion: UpdateChecker.currentVersion())
        guard let archiveAsset = release.assets.first(where: { $0.name == TinyASRSpec.helperArchiveName }),
              let checksumAsset = release.assets.first(where: { $0.name == TinyASRSpec.helperChecksumName }) else {
            throw AppFailure(L("asr.tinyasr.error.helperUnavailable"))
        }

        // Private staging next to the destination, matching the old install
        // script; only a fully verified directory is ever published.
        let stage = AppPaths.modelDirectory.appendingPathComponent(".tinyasr-stage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: stage) }

        // Aggregate 0..1 across the three serial downloads; blobs are pinned
        // sizes, the helper archive span uses the published asset size.
        let spans = ProgressSpan(
            total: max(archiveAsset.size ?? 0, 0) + TinyASRSpec.recognizerCompressedBytes + TinyASRSpec.vadCompressedBytes,
            sink: progress)

        // 1. helper archive: checksum sidecar first, then the archive itself.
        let expectedArchiveHash = try await Self.fetchChecksum(checksumAsset.browser_download_url)
        let archive = stage.appendingPathComponent(TinyASRSpec.helperArchiveName)
        let archiveBytes = max(archiveAsset.size ?? 0, 0)
        let archiveDownloader = ModelDownload(destination: archive,
                                              expectedBytes: max(archiveBytes, 1),
                                              progress: spans.next(archiveBytes > 0 ? archiveBytes : Self.helperSizeEstimate))
        try await archiveDownloader.fetch(archiveAsset.browser_download_url)
        try Task.checkCancellation()
        if let publishedSize = archiveAsset.size,
           (try? FileManager.default.attributesOfItem(atPath: archive.path))?[.size] as? NSNumber != NSNumber(value: publishedSize) {
            throw AppFailure(L("error.integrity"))
        }
        guard try await Self.sha256Hex(archive) == expectedArchiveHash else {
            throw AppFailure(L("error.integrity"))
        }

        // 2. extract exactly the expected flat members; bytes always flow into
        //    files this code created, so archive entries cannot choose paths.
        try await Self.validateArchiveLayout(archive)
        let helper = stage.appendingPathComponent(TinyASRSpec.executable)
        for member in TinyASRSpec.helperArchiveMembers {
            let permissions = member == TinyASRSpec.executable ? 0o700 : 0o600
            let written = try await Self.runToolWritingOutput(URL(fileURLWithPath: "/usr/bin/tar"),
                ["-xzOf", archive.path, member], output: stage.appendingPathComponent(member),
                permissions: permissions, timeout: 120, errorMessage: L("asr.tinyasr.error.archive"))
            guard written > 0 else { throw AppFailure(L("asr.tinyasr.error.archive")) }
        }
        try FileManager.default.removeItem(at: archive)
        guard Self.isMachO(helper) else { throw AppFailure(L("asr.tinyasr.error.archive")) }

        // 3. pinned recognizer and VAD blobs: download, verify size+SHA-256 of
        //    the compressed bytes, then decompress into the staging directory.
        for pin in [Self.recognizerPin, Self.vadPin] {
            let compressed = stage.appendingPathComponent(pin.compressedName)
            let downloader = ModelDownload(destination: compressed, expectedBytes: pin.bytes,
                                           progress: spans.next(pin.bytes))
            try await downloader.fetch(pin.url)
            try Task.checkCancellation()
            guard try await Self.fileMatches(compressed, bytes: pin.bytes, sha256: pin.sha256) else {
                throw AppFailure(L("error.integrity"))
            }
            let written = try await Self.runToolWritingOutput(URL(fileURLWithPath: "/usr/bin/gzip"),
                ["-dc", compressed.path], output: stage.appendingPathComponent(pin.outputName),
                permissions: 0o600, timeout: 300, errorMessage: L("asr.tinyasr.error.decompress"))
            guard written > 0 else { throw AppFailure(L("asr.tinyasr.error.decompress")) }
            try FileManager.default.removeItem(at: compressed)
        }

        // 4. the staged helper must load exactly these files or nothing ships.
        let checkResult = try await Command.run(helper, ["--check",
            stage.appendingPathComponent(TinyASRSpec.filename).path,
            stage.appendingPathComponent(TinyASRSpec.vad).path], timeout: 45)
        try Task.checkCancellation()
        guard checkResult.status == 0 else {
            throw AppFailure(L("asr.tinyasr.error.validate") + "\n" + checkResult.output)
        }

        // 5. final permissions and the revision marker the install detector
        //    reads, then one atomic rename publishes the complete directory.
        try AppPaths.writePrivate(Data((TinyASRSpec.revision + "\n").utf8),
                                  to: stage.appendingPathComponent("revision"))
        try AppPaths.writePrivate(Data((Self.helperPolicy + "\n").utf8),
                                  to: stage.appendingPathComponent(Self.helperPolicyFile))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stage.path)
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: stage, to: AppPaths.tinyASRDirectory)
        progress(1)
    }

    enum Registration { case unchanged, register, unregister }

    /// An installed secondary model is also addressable directly through the API.
    /// Keep its files for retry when an offline upgrade fails, but never advertise
    /// an incompatible managed helper or overwrite a custom model path.
    static func prepareForLaunch(selected: String, configuredPath: String?, installed: Bool,
                                 update: () async throws -> Void) async throws -> Registration {
        let required = selected == TinyASRSpec.id
        if !required, let configuredPath, configuredPath != AppPaths.tinyASRModel.path { return .unchanged }
        guard installed else {
            if required { throw AppFailure(L("asr.tinyasr.error.missing")) }
            return configuredPath == nil ? .unchanged : .unregister
        }
        try Task.checkCancellation()
        do {
            try await update()
            try Task.checkCancellation()
            return .register
        } catch {
            if required || error is CancellationError { throw error }
            try Task.checkCancellation()
            return configuredPath == nil ? .unchanged : .unregister
        }
    }

    static func helperIsCurrent(in directory: URL) -> Bool {
        let marker = directory.appendingPathComponent(helperPolicyFile)
        return (try? String(contentsOf: marker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)) == helperPolicy
    }

    /// Upgrade only the separately distributed helper, keeping the model and VAD.
    func ensureCurrentHelper() async throws {
        let directory = AppPaths.tinyASRDirectory
        let marker = directory.appendingPathComponent(Self.helperPolicyFile)
        if Self.helperIsCurrent(in: directory) { return }
        guard AppPaths.tinyASRInstalled else { throw AppFailure(L("asr.tinyasr.error.missing")) }
        let release = try await Self.helperRelease(currentVersion: UpdateChecker.currentVersion())
        guard let archiveAsset = release.assets.first(where: { $0.name == TinyASRSpec.helperArchiveName }),
              let checksumAsset = release.assets.first(where: { $0.name == TinyASRSpec.helperChecksumName }) else {
            throw AppFailure(L("asr.tinyasr.error.helperUnavailable"))
        }
        let stage = directory.appendingPathComponent(".helper-update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: stage) }
        let hash = try await Self.fetchChecksum(checksumAsset.browser_download_url)
        let archive = stage.appendingPathComponent(TinyASRSpec.helperArchiveName)
        let download = ModelDownload(destination: archive, expectedBytes: max(archiveAsset.size ?? 0, 1), progress: { _ in })
        try await download.fetch(archiveAsset.browser_download_url)
        if let size = archiveAsset.size,
           (try? FileManager.default.attributesOfItem(atPath: archive.path))?[.size] as? NSNumber != NSNumber(value: size) {
            throw AppFailure(L("error.integrity"))
        }
        guard try await Self.sha256Hex(archive) == hash else { throw AppFailure(L("error.integrity")) }
        try await Self.validateArchiveLayout(archive)
        let helper = stage.appendingPathComponent(TinyASRSpec.executable)
        let written = try await Self.runToolWritingOutput(URL(fileURLWithPath: "/usr/bin/tar"),
            ["-xzOf", archive.path, TinyASRSpec.executable], output: helper, permissions: 0o700,
            timeout: 120, errorMessage: L("asr.tinyasr.error.archive"))
        guard written > 0, Self.isMachO(helper) else { throw AppFailure(L("asr.tinyasr.error.archive")) }
        let checked = try await Command.run(helper, ["--check", AppPaths.tinyASRModel.path,
            directory.appendingPathComponent(TinyASRSpec.vad).path], timeout: 45)
        try Task.checkCancellation()
        guard checked.status == 0 else { throw AppFailure(L("asr.tinyasr.error.validate")) }
        let installed = directory.appendingPathComponent(TinyASRSpec.executable)
        guard rename(helper.path, installed.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try AppPaths.writePrivate(Data((Self.helperPolicy + "\n").utf8), to: marker)
    }

    // MARK: - Release resolution

    private struct HelperRelease: Decodable {
        let tag_name: String
        struct Asset: Decodable {
            let name: String
            let browser_download_url: URL
            let size: Int64?
        }
        let assets: [Asset]
    }

    /// Resolve only the running app's release: older helper releases can have
    /// different language policy even when their wire protocol is compatible.
    private static func helperRelease(currentVersion: String) async throws -> HelperRelease {
        let url = URL(string: "https://api.github.com/repos/\(UpdateChecker.repository)/releases?per_page=30")!
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw AppFailure(L("update.error.network"))
        }
        let releases = try JSONDecoder().decode([HelperRelease].self, from: data)
        let usable = releases.filter { release in
            let names = release.assets.map { $0.name }
            return names.contains(TinyASRSpec.helperArchiveName) && names.contains(TinyASRSpec.helperChecksumName)
        }
        let tagged = "v" + currentVersion
        if let exact = usable.first(where: { $0.tag_name == tagged || $0.tag_name == currentVersion }) {
            return exact
        }
        throw AppFailure(L("asr.tinyasr.error.helperUnavailable"))
    }

    // MARK: - Pins

    private struct BlobPin {
        let url: URL
        let compressedName: String
        let outputName: String
        let bytes: Int64
        let sha256: String
    }
    private static let recognizerPin = BlobPin(
        url: TinyASRSpec.recognizerURL, compressedName: TinyASRSpec.recognizerGzName,
        outputName: TinyASRSpec.filename, bytes: TinyASRSpec.recognizerCompressedBytes,
        sha256: TinyASRSpec.recognizerSha256)
    private static let vadPin = BlobPin(
        url: TinyASRSpec.vadURL, compressedName: TinyASRSpec.vadGzName,
        outputName: TinyASRSpec.vad, bytes: TinyASRSpec.vadCompressedBytes,
        sha256: TinyASRSpec.vadSha256)

    // MARK: - Verification helpers

    private static func validateArchiveLayout(_ archive: URL) async throws {
        let tar = URL(fileURLWithPath: "/usr/bin/tar")
        guard FileManager.default.isExecutableFile(atPath: tar.path) else {
            throw AppFailure(L("asr.tinyasr.error.archive"))
        }
        let result = try await Command.run(tar, ["-tzf", archive.path], timeout: 60)
        guard result.status == 0 else { throw AppFailure(L("asr.tinyasr.error.archive")) }
        let listed = Set(result.output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
        guard Set(TinyASRSpec.helperArchiveMembers).isSubset(of: listed) else {
            throw AppFailure(L("asr.tinyasr.error.archive"))
        }
    }

    /// Sidecar parsing identical to the app updater: first whitespace token,
    /// lowercased, 64 hex digits.
    private static func fetchChecksum(_ url: URL) async throws -> String {
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw AppFailure(L("error.download")) }
        let hash = String(data: data, encoding: .utf8)?
            .split(whereSeparator: { $0 == " " || $0 == "\n" }).first.map(String.init)?
            .lowercased() ?? ""
        guard hash.count == 64, hash.allSatisfy({ $0.isHexDigit }) else {
            throw AppFailure(L("error.integrity"))
        }
        return hash
    }

    private static func fileMatches(_ url: URL, bytes: Int64, sha256 expected: String) async throws -> Bool {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard (attributes[.size] as? NSNumber)?.int64Value == bytes else { return false }
        return try await sha256Hex(url) == expected
    }

    private static func sha256Hex(_ file: URL) async throws -> String {
        let task = Task.detached(priority: .utility) { () -> String in
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var digest = SHA256()
            while true {
                try Task.checkCancellation()
                let data = try autoreleasepool { try handle.read(upToCount: 1 << 20) ?? Data() }
                if data.isEmpty { break }
                digest.update(data: data)
            }
            return digest.finalize().map { String(format: "%02x", $0) }.joined()
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// Mach-O magics (both endiannesses, thin and fat). The binary is ad-hoc
    /// (linker) signed upstream; the checksum sidecar plus this guard prove it
    /// is an executable before it is ever launched. No codesigning happens here.
    private static func isMachO(_ file: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4), data.count == 4 else { return false }
        let magic = data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        switch magic {
        case 0xFEEDFACF, 0xFEEDFACE, 0xCFFAEDFE, 0xCEFAEDFE: return true
        default: return false
        }
    }

    // MARK: - Child process plumbing

    /// Streams `tool` stdout into a file this code created and returns the
    /// written byte count. System tools only, no shell; the child is killed on
    /// timeout and on task cancellation.
    private static func runToolWritingOutput(_ tool: URL, _ arguments: [String], output: URL,
                                             permissions: Int, timeout: TimeInterval,
                                             errorMessage: String) async throws -> Int64 {
        guard FileManager.default.isExecutableFile(atPath: tool.path) else {
            throw AppFailure(errorMessage)
        }
        guard FileManager.default.createFile(atPath: output.path, contents: nil,
                                             attributes: [.posixPermissions: permissions]) else {
            throw AppFailure(errorMessage)
        }
        let ticket = ChildTicket()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int64, Error>) in
                DispatchQueue.global(qos: .utility).async {
                    do {
                        let handle = try FileHandle(forWritingTo: output)
                        defer { try? handle.close() }
                        let child = Process()
                        child.executableURL = tool
                        child.arguments = arguments
                        child.standardOutput = handle
                        child.standardError = Pipe()
                        child.standardInput = FileHandle.nullDevice
                        try ticket.start(child)
                        let deadline = DispatchWorkItem { ticket.cancel(timeout: true) }
                        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
                        child.waitUntilExit()
                        deadline.cancel()
                        if ticket.wasCancelled {
                            if ticket.didTimeOut { throw AppFailure(errorMessage) }
                            throw CancellationError()
                        }
                        guard child.terminationReason == .exit, child.terminationStatus == 0 else {
                            throw AppFailure(errorMessage)
                        }
                        let written = ((try? FileManager.default.attributesOfItem(atPath: output.path))?[.size] as? NSNumber)?.int64Value ?? 0
                        continuation.resume(returning: written)
                    } catch {
                        ticket.cancel()
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: { ticket.cancel() }
    }
}

/// Owns only its child process; mirrors Platform's private ProcessTicket so
/// cancellation terminates (and then SIGKILLs) the tool instead of leaving it
/// writing into a deleted staging directory. `didTimeOut` is set only when the
/// deadline actually terminated a still-running child, so a finished-by-itself
/// child is never misreported.
private final class ChildTicket: @unchecked Sendable {
    private let lock = NSLock()
    private var child: Process?
    private var cancelled = false
    private var timedOut = false
    var wasCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }
    var didTimeOut: Bool {
        lock.lock(); defer { lock.unlock() }
        return timedOut
    }
    func start(_ process: Process) throws {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { throw CancellationError() }
        try process.run()
        child = process
    }
    func cancel(timeout: Bool = false) {
        lock.lock(); cancelled = true; let process = child; child = nil; lock.unlock()
        guard let process, process.isRunning else { return }
        if timeout {
            lock.lock(); timedOut = true; lock.unlock()
        }
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
        }
    }
}

/// Aggregate 0..1 progress for the three serial downloads. `next` reserves a
/// span in download order; the returned closure is called from the download
/// delegate queue and forwards the combined fraction to one sink.
private final class ProgressSpan: @unchecked Sendable {
    private let sink: @Sendable (Double?) -> Void
    private let total: Int64
    private var offset: Int64
    private let lock = NSLock()

    init(total: Int64, sink: @escaping @Sendable (Double?) -> Void) {
        self.total = max(total, 1)
        self.offset = 0
        self.sink = sink
    }

    func next(_ bytes: Int64) -> @Sendable (Double?) -> Void {
        lock.lock()
        let base = offset
        offset += bytes
        lock.unlock()
        let span = max(bytes, 1)
        let total = self.total
        return { fraction in
            guard let fraction else { self.sink(nil); return }
            let value = Double(base) / Double(total) + min(max(fraction, 0), 1) * Double(span) / Double(total)
            self.sink(min(max(value, 0), 1))
        }
    }
}
#endif
