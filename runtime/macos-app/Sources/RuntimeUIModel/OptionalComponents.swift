import Foundation

/// Optional model *assets*. A downloaded weight file is not an implemented inference feature.
/// Keep this manifest independent of SwiftUI so it can be validated on Linux and in tests.
public enum OptionalComponent: String, CaseIterable, Hashable, Identifiable, Sendable {
    case smartTurn = "smart-turn"
    case weSpeaker = "we-speaker"
    case localVQE = "local-vqe"
    case lsEEND = "ls-eend"
    case forcedAlignment = "forced-alignment"
    case nemotronDiarization = "nemotron-diarization"

    public var id: String { rawValue }
    public var titleKey: String { "optional.\(rawValue).title" }
    public var detailKey: String { "optional.\(rawValue).detail" }
    public var sizeKey: String { "optional.\(rawValue).size" }
    public var icon: String {
        switch self {
        case .smartTurn: "brain.head.profile"
        case .weSpeaker: "person.2.wave.2"
        case .localVQE: "waveform.path"
        case .lsEEND: "person.3.sequence"
        case .forcedAlignment: "text.word.spacing"
        case .nemotronDiarization: "person.2"
        }
    }

    /// Single-file weight assets only. `nemotronDiarization` is a managed
    /// two-asset install (Wavo binary + GGUF) handled by its own spec below,
    /// `localVQE` is a managed Core ML bundle handled by `LocalVqeSpec`.
    public var asset: OptionalAssetSpec? {
        switch self {
        case .smartTurn:
            return OptionalAssetSpec(
                fileName: "smart-turn-v3.2-cpu.onnx", bytes: 8_679_182,
                sha256: "2bb026316b14a660486a75b1733cd3fbab8c2fd0314dc9af7be49f8cca967e4f",
                urlString: "https://huggingface.co/pipecat-ai/smart-turn-v3/resolve/main/smart-turn-v3.2-cpu.onnx")
        case .weSpeaker:
            return OptionalAssetSpec(
                fileName: "voxceleb_resnet34_LM.onnx", bytes: 26_530_309,
                sha256: "7bb2f06e9df17cdf1ef14ee8a15ab08ed28e8d0ef5054ee135741560df2ec068",
                urlString: "https://huggingface.co/Wespeaker/wespeaker-voxceleb-resnet34-LM/resolve/main/voxceleb_resnet34_LM.onnx")
        case .forcedAlignment:
            return OptionalAssetSpec(
                fileName: "gigaam-multilingual-large-ctc-Q8_0.gguf", bytes: 711_746_112,
                sha256: "db9dc408b9afaafbecc062d2b00a33038db86e212098ce1b3732c6e453e2d4c9",
                urlString: "https://huggingface.co/vladkens/gigaam-multilingual-large-ctc-gguf/resolve/39b8d193ff3109455867211425fc8db89914fb84/gigaam-multilingual-large-ctc-Q8_0.gguf")
        case .localVQE, .lsEEND:
            // LocalVQE is a managed Core ML bundle (LocalVqeSpec/LocalVqeManagedInstall);
            // LS-EEND still has no driver.
            return nil
        case .nemotronDiarization:
            return nil
        }
    }

    /// Daemon-side model name of an optional model that stays resident in
    /// memory after use; removal asks the daemon to unload it first.
    public var residentModel: String? {
        switch self {
        case .smartTurn: "smart-turn"
        case .localVQE: "local-vqe"
        case .forcedAlignment: "gigaam-multilingual-ctc"
        case .weSpeaker, .lsEEND, .nemotronDiarization: nil
        }
    }
}

/// Managed install of the optional post-transcription diarization engine:
/// the trusted Wavo 0.6.0 CLI plus the pinned Nemotron 3 GGUF weights.
/// The daemon consumes both directly as local files; it never fetches them.
public enum NemotronDiarizationSpec {
    /// Canonical installed layout:
    /// `<support>/OptionalModels/nemotron-diarization/{wavo, model.gguf}`
    /// with sibling `nemotron-diarization.lock` for the install/lock lifecycle.
    /// The extracted Mach-O executable is pinned by exact content (verified
    /// after tar extraction and again at every scan): 14,691,368 bytes.
    public static let executableBytes: Int64 = 14_691_368
    public static let componentId = OptionalComponent.nemotronDiarization.id
    public static let installDirectoryName = "nemotron-diarization"
    public static let lockFileName = "nemotron-diarization.lock"
    public static let executableName = "wavo"
    public static let modelFileName = "model.gguf"
    /// Extracted executable pinned by exact content hash.
    public static let executableSha256 = "f640230c8983791c16c2bd38ac42caaf9c516bc46fff45e955cc37d3256b3652"

    /// Upstream release tarball pinned by exact size and SHA-256.
    public static let engineAsset = OptionalAssetSpec(
        fileName: "wavo-v0.6.0-aarch64-apple-darwin.tar.gz",
        bytes: 17_422_551,
        sha256: "73bef04a24a7984a047146e01855429881c3dd1c70b11391f46cccdd69b9457a",
        urlString: "https://github.com/vladkens/wavo/releases/download/v0.6.0/wavo-v0.6.0-aarch64-apple-darwin.tar.gz")

    /// Trusted upstream revision pinned by exact commit, never a moving tag.
    public static let modelRepository = "mudler/Nemotron-3-Diarization-GGUF"
    public static let modelRevision = "4ff894d7390caf5833f7d5520494847a7b377797"
    public static let modelFile = "nemotron-3-diarization-q8_0.gguf"
    public static let modelBytes: Int64 = 108_674_112
    public static let modelSha256 = "5fc242eae535d7b4ab59fd019b6fff2731b9772508b235cec89f44b1b1cc66d9"
    public static var modelURL: URL {
        URL(string: "https://huggingface.co/\(modelRepository)/resolve/\(modelRevision)/\(modelFile)")!
    }

    /// Exact member the trusted archive must contain at its root. Only this
    /// executable is extracted; archive symlinks and other members are ignored.
    public static let archiveMemberName = "wavo"

    /// Combined byte count shown in the UI before install.
    public static var totalBytes: Int64 { engineAsset.bytes + modelBytes }

    public static var isPinned: Bool {
        engineAsset.isValidTarball
            && executableBytes > 0
            && executableSha256.count == 64
            && modelRevision.count == 40
            && modelSha256.count == 64
            && modelBytes > 0
            && modelURL.host == "huggingface.co"
            && modelURL.path.contains("/resolve/\(modelRevision)/")
            && !modelURL.path.contains("/resolve/main/")
    }
}

/// Managed install of the optional LocalVQE speech enhancement engine:
/// one pinned four-file Core ML bundle consumed by the bundled sr-enhance
/// sidecar. The daemon consumes it directly as local files; it never fetches it.
public enum LocalVqeSpec {
    /// Canonical installed layout:
    /// `<support>/OptionalModels/local-vqe/localvqe-v1.3-4.8M-16ms.mlmodelc/…`
    /// with sibling `local-vqe.lock` for the install/lock lifecycle.
    /// The daemon holds the same lock while the bundle is loaded.
    public static let repository = "FluidInference/localvqe-coreml"
    /// Trusted upstream revision pinned by exact commit, never a moving tag.
    public static let revision = "4205430781c240397073d6f7bf676fb4c732fc12"
    public static let directoryName = "local-vqe"
    public static let bundleName = "localvqe-v1.3-4.8M-16ms.mlmodelc"
    public static let lockFileName = "local-vqe.lock"
    public static let engine = "localvqe-v1.3-4.8M-16ms"

    public struct File: Sendable {
        public let path: String
        public let bytes: Int64
        public let sha256: String
    }

    /// Bundle members relative to `bundleName`, pinned by exact size and SHA-256.
    public static let files: [File] = [
        File(path: "analytics/coremldata.bin", bytes: 243,
             sha256: "b38b26719f7fdb1d37d0ea66e2a72c0cb2f111105b606636d733b958ea3d7892"),
        File(path: "coremldata.bin", bytes: 3528,
             sha256: "795709e1ad528f94a7d76226e0e408d1897ee0a6603d32fdfad9ffb5b668fd22"),
        File(path: "model.mil", bytes: 311_978,
             sha256: "8dddf32c801cdb90329e43748a46e9321ef2b14c8d41d6515c541c81a43cbbf4"),
        File(path: "weights/weight.bin", bytes: 19_281_728,
             sha256: "fc5f290cbfb497718d9d9568ee965c352bfe4663bab49b30a10e91f8fcfff826"),
    ]

    /// Combined byte count shown in the UI before install.
    public static var totalBytes: Int64 { files.reduce(0) { $0 + $1.bytes } }

    public static func fileURL(for file: File) -> URL {
        URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(bundleName)/\(file.path)")!
    }

    public static var isPinned: Bool {
        revision.count == 40
            && revision.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
            && files.count == 4
            && totalBytes > 0
            && files.allSatisfy { file in
                file.bytes > 0 && file.sha256.count == 64 && file.sha256.utf8.allSatisfy {
                    ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
                }
            }
    }
}

public struct OptionalAssetSpec: Sendable {
    public let fileName: String
    public let bytes: Int64
    public let sha256: String
    public let urlString: String

    public var url: URL { URL(string: urlString)! }
    public var isValid: Bool {
        bytes > 0 && sha256.count == 64 && sha256.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
        } && url.scheme == "https" && url.host == "huggingface.co" && !fileName.contains("/")
    }
    /// GitHub release tarballs use the same size+sha256 pinning but a different host.
    public var isValidTarball: Bool {
        bytes > 0 && sha256.count == 64 && sha256.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
        } && url.scheme == "https" && url.host == "github.com" && !fileName.contains("/")
    }
}
