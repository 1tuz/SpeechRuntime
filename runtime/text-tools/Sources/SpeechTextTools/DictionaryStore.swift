import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public actor DictionaryStore {
    public nonisolated static let maximumBytes = 4_194_304
    public nonisolated let url: URL
    public nonisolated static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/SpeechRuntime/dictionary.json")
    }
    private var lastGood: DictionaryDocument?
    private var lastGoodData: Data?

    public init(url: URL = DictionaryStore.defaultURL) { self.url = url }

    public func load(createIfMissing: Bool = false) throws -> DictionarySnapshot {
        try withLock {
            let current: Data?
            do { current = try readCurrent() }
            catch DictionaryError.unsafeFile { throw DictionaryError.unsafeFile }
            catch {
                return DictionarySnapshot(document: lastGood ?? DictionaryDocument(), sourceData: lastGoodData, warning: "Dictionary could not be read; previous good version is retained. \(error.localizedDescription)")
            }
            guard let data = current else {
                lastGood = DictionaryDocument(); lastGoodData = nil
                if createIfMissing {
                    let starter = DictionaryDocument.starter
                    return try write(starter, expected: nil)
                }
                return DictionarySnapshot(document: DictionaryDocument(), sourceData: nil)
            }
            do {
                let doc = try JSONDecoder().decode(DictionaryDocument.self, from: data)
                try doc.validate()
                lastGood = doc; lastGoodData = data
                return DictionarySnapshot(document: doc, sourceData: data)
            } catch {
                return DictionarySnapshot(document: lastGood ?? DictionaryDocument(), sourceData: lastGoodData, warning: "Dictionary is invalid; previous good version is retained. \(error.localizedDescription)")
            }
        }
    }

    public func save(_ document: DictionaryDocument, expected: Data?) throws -> DictionarySnapshot {
        try document.validate()
        return try withLock { try write(document, expected: expected) }
    }

    /// Writes `document` only when the dictionary file is absent. Returns whether it was installed.
    /// Unlike `save`, preserves `revision` and does not increment it.
    public func installIfMissing(_ document: DictionaryDocument) throws -> Bool {
        try document.validate()
        return try withLock {
            guard try readCurrent() == nil else { return false }
            _ = try write(document, expected: nil, bumpRevision: false)
            return true
        }
    }

    private func write(_ document: DictionaryDocument, expected: Data?, bumpRevision: Bool = true) throws -> DictionarySnapshot {
        let current = try readCurrent()
        guard current == expected else { throw DictionaryError.changed }
        if let current {
            do { let existing = try JSONDecoder().decode(DictionaryDocument.self, from: current); try existing.validate() }
            catch { throw DictionaryError.invalid("refusing to overwrite an invalid dictionary") }
        }
        var saved = document
        if bumpRevision {
            let currentRevision = try current.map { try JSONDecoder().decode(DictionaryDocument.self, from: $0).revision } ?? document.revision
            guard max(currentRevision, document.revision) < Int.max else { throw DictionaryError.invalid("revision limit reached") }
            saved.revision = max(currentRevision, document.revision) + 1
        }
        try saved.validate()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(saved)
        guard data.count <= Self.maximumBytes else { throw DictionaryError.tooLarge }
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let temp = dir.appendingPathComponent(".dictionary-\(UUID().uuidString).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
        guard fd >= 0 else { throw DictionaryError.io(String(cString: strerror(errno))) }
        defer { try? FileManager.default.removeItem(at: temp) }
        var ok = true
        data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                #if canImport(Darwin)
                let n = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                #else
                let n = Glibc.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                #endif
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { ok = false; break }; offset += n
            }
        }
        if ok && fsync(fd) != 0 { ok = false }
        _ = close(fd)
        guard ok else { try? FileManager.default.removeItem(at: temp); throw DictionaryError.io(String(cString: strerror(errno))) }
        // Recheck optimistically before replacement. flock coordinates cooperating stores;
        // an external editor that ignores the lock can still race this check and rename.
        guard try readCurrent() == expected else { try? FileManager.default.removeItem(at: temp); throw DictionaryError.changed }
        guard rename(temp.path, url.path) == 0 else { try? FileManager.default.removeItem(at: temp); throw DictionaryError.io(String(cString: strerror(errno))) }
        lastGood = saved
        lastGoodData = data
        return DictionarySnapshot(document: saved, sourceData: data)
    }

    private func readCurrent() throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 {
            if errno == ENOENT { return nil }
            if errno == ELOOP { throw DictionaryError.unsafeFile }
            throw DictionaryError.io(String(cString: strerror(errno)))
        }
        defer { _ = close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw DictionaryError.io(String(cString: strerror(errno))) }
        guard (st.st_mode & S_IFMT) == S_IFREG else { throw DictionaryError.unsafeFile }
        guard st.st_size <= Self.maximumBytes else { throw DictionaryError.tooLarge }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n == 0 { break }
            if n < 0 { if errno == EINTR { continue }; throw DictionaryError.io(String(cString: strerror(errno))) }
            guard data.count + n <= Self.maximumBytes else { throw DictionaryError.tooLarge }
            data.append(contentsOf: buffer[0..<n])
        }
        return data
    }

    private func withLock<T>(_ body: () throws -> T) throws -> T {
        let lockURL = url.appendingPathExtension("lock")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK, mode_t(0o600))
        guard fd >= 0 else {
            if errno == ELOOP { throw DictionaryError.unsafeFile }
            throw DictionaryError.io(String(cString: strerror(errno)))
        }
        defer { _ = flock(fd, LOCK_UN); _ = close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { throw DictionaryError.unsafeFile }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK || errno == EAGAIN { throw DictionaryError.busy }
            throw DictionaryError.io(String(cString: strerror(errno)))
        }
        return try body()
    }
}
