// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SpeechRuntimeMenu",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "SpeechRuntimeApp", targets: ["SpeechRuntimeApp"])],
    dependencies: [.package(path: "../daemon"), .package(path: "../text-tools")],
    targets: [
        .target(name: "RuntimeUIModel"),
        .target(name: "ProcessMetrics", publicHeadersPath: "include"),
        .executableTarget(
            name: "SpeechRuntimeApp", dependencies: ["RuntimeUIModel", "ProcessMetrics",
                .product(name: "SpeechRuntimeCore", package: "daemon"),
                .product(name: "SpeechTextTools", package: "text-tools")],
            resources: [.process("Resources")]
        ),
        .testTarget(name: "RuntimeUIModelTests", dependencies: ["RuntimeUIModel"]),
        .testTarget(name: "SpeechRuntimeAppTests", dependencies: ["SpeechRuntimeApp", .product(name: "SpeechRuntimeCore", package: "daemon")]),
    ],
    swiftLanguageModes: [.v5]
)
