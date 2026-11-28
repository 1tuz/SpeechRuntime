import CryptoKit
import Foundation

/// Pinned manifest of the LocalVQE Core ML bundle that `sr-enhance` is
/// allowed to run, plus the verifier that guards it.
///
/// The pin is verified against Hugging Face Hub metadata (see
/// `experiments/localvqe/MODEL_LOCK.json` and `Scripts/fetch-model.py` in the
/// repository). These values must never change in place: a new bundle is a
/// new engine and gets a new pin.
public enum LocalVqeBundle {
    public static let repository = "FluidInference/localvqe-coreml"
    public static let revision = "4205430781c240397073d6f7bf676fb4c732fc12"
    /// Bundle directory inside the repository, and the only directory name
    /// `LocalVqeManager(config:modelDirectory:)` resolves for the pinned
    /// variant/chunk (`localvqe-v1.3-4.8M` + `16ms`).
    public static let directoryName = "localvqe-v1.3-4.8M-16ms.mlmodelc"
    /// Engine name reported on the wire.
    public static let engine = "localvqe-v1.3-4.8M-16ms"
    public static let license = "Apache-2.0"

    public struct File: Sendable {
        public let path: String
        public let bytes: Int64
        public let sha256: String

        public init(path: String, bytes: Int64, sha256: String) {
            self.path = path
            self.bytes = bytes
            self.sha256 = sha256
        }
    }

    /// Pinned files, relative to the bundle directory.
    public static let files: [File] = [
        File(
            path: "analytics/coremldata.bin",
            bytes: 243,
            sha256: "b38b26719f7fdb1d37d0ea66e2a72c0cb2f111105b606636d733b958ea3d7892"
        ),
        File(
            path: "coremldata.bin",
            bytes: 3528,
            sha256: "795709e1ad528f94a7d76226e0e408d1897ee0a6603d32fdfad9ffb5b668fd22"
        ),
        File(
            path: "model.mil",
            bytes: 311978,
            sha256: "8dddf32c801cdb90329e43748a46e9321ef2b14c8d41d6515c541c81a43cbbf4"
        ),
        File(
            path: "weights/weight.bin",
            bytes: 19281728,
            sha256: "fc5f290cbfb497718d9d9568ee965c352bfe4663bab49b30a10e91f8fcfff826"
        ),
    ]

    public static var totalBytes: Int64 {
        files.reduce(0) { $0 + $1.bytes }
    }

    public enum VerificationError: Error, Equatable, CustomStringConvertible {
        case notDirectory
        case missing(String)
        case size(String)
        case digest(String)
        case unexpected(String)
        case unreadable(String)

        public var description: String {
            switch self {
            case .notDirectory:
                return "bundle is not a directory"
            case .missing(let path):
                return "missing file '\(path)'"
            case .size(let path):
                return "size mismatch for '\(path)'"
            case .digest(let path):
                return "sha256 mismatch for '\(path)'"
            case .unexpected(let path):
                return "unexpected entry '\(path)'"
            case .unreadable(let path):
                return "unreadable entry '\(path)'"
            }
        }
    }

    /// The bundle must be a directory that contains exactly `files`
    /// (recursively; symlinks count as unexpected), each with the pinned size
    /// and SHA-256. Hashing runs on CryptoKit in 1 MiB chunks.
    public static func verify(bundle: URL) throws {
        try verify(bundle: bundle, files: files)
    }

    /// Internal hook so tests can exercise the verifier against a tiny
    /// manifest; the public entry point always passes the pinned manifest.
    static func verify(bundle: URL, files: [File]) throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: bundle.path, isDirectory: &isDirectory),
            isDirectory.boolValue
        else {
            throw VerificationError.notDirectory
        }

        let present = try collectEntries(directory: bundle, prefix: "")

        let expectedNames = Set(files.map(\.path))
        for file in files where !present.keys.contains(file.path) {
            throw VerificationError.missing(file.path)
        }
        for name in present.keys.sorted() where !expectedNames.contains(name) {
            throw VerificationError.unexpected(name)
        }

        // Sizes first (cheap), then digests, so a truncated file is reported
        // as a size error even when its content is also wrong.
        for file in files {
            let url = present[file.path]!
            guard let size = try fileSize(at: url) else {
                throw VerificationError.unreadable(file.path)
            }
            if size != file.bytes {
                throw VerificationError.size(file.path)
            }
        }
        for file in files {
            let url = present[file.path]!
            let digest = try sha256Hex(at: url)
            if digest != file.sha256 {
                throw VerificationError.digest(file.path)
            }
        }
    }

    /// Recursive walk of `directory` producing `relative/path -> URL` for
    /// every regular file. Symlinks and anything that is neither a regular
    /// file nor a directory are unexpected.
    private static func collectEntries(directory: URL, prefix: String) throws -> [String: URL] {
        var result: [String: URL] = [:]
        let items: [URL]
        do {
            items = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil, options: [])
        } catch {
            throw VerificationError.unreadable(prefix.isEmpty ? directory.path : prefix)
        }
        for item in items {
            let relative = prefix.isEmpty ? item.lastPathComponent : prefix + "/" + item.lastPathComponent
            guard
                let values = try? item.resourceValues(
                    forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            else {
                throw VerificationError.unreadable(relative)
            }
            if values.isSymbolicLink == true {
                throw VerificationError.unexpected(relative)
            }
            if values.isDirectory == true {
                for (path, url) in try collectEntries(directory: item, prefix: relative) {
                    result[path] = url
                }
            } else if values.isRegularFile == true {
                result[relative] = item
            } else {
                throw VerificationError.unexpected(relative)
            }
        }
        return result
    }

    private static func fileSize(at url: URL) throws -> Int64? {
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey])
            return values.fileSize.map(Int64.init)
        } catch {
            throw VerificationError.unreadable(url.path)
        }
    }

    private static func sha256Hex(at url: URL) throws -> String {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw VerificationError.unreadable(url.path)
        }
        defer {
            try? handle.close()
        }
        var hasher = SHA256()
        do {
            while let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
        } catch {
            throw VerificationError.unreadable(url.path)
        }
        return hex(hasher.finalize())
    }

    private static let chunkSize = 1 << 20

    private static func hex(_ digest: SHA256Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
