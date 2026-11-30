// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SpeechRuntimeMenu",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "SpeechRuntimeApp", targets: ["SpeechRuntimeApp"])],
    dependencies: [.package(path: "../daemon")],
    targets: [
        .target(name: "RuntimeUIModel"),
        .target(name: "ProcessMetrics", publicHeadersPath: "include"),
        .executableTarget(
            name: "SpeechRuntimeApp", dependencies: ["RuntimeUIModel", "ProcessMetrics",
                .product(name: "SpeechRuntimeCore", package: "daemon")],
            resources: [.process("Resources")]
        ),
        .testTarget(name: "RuntimeUIModelTests", dependencies: ["RuntimeUIModel"]),
        .testTarget(name: "SpeechRuntimeAppTests", dependencies: ["SpeechRuntimeApp", .product(name: "SpeechRuntimeCore", package: "daemon")]),
    ],
    swiftLanguageModes: [.v5]
)
