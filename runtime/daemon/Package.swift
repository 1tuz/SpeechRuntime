// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SpeechRuntime",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "speech-runtime", targets: ["SpeechRuntimeDaemon"]),
        .executable(name: "sr", targets: ["SRCLI"]),
        .library(name: "SpeechRuntimeCore", targets: ["SpeechRuntimeCore"]),
    ],
    dependencies: [.package(path: "../text-tools")],
    targets: [
        .target(name: "SpeechRuntimeCore", dependencies: [
            .product(name: "SpeechTextTools", package: "text-tools"),
        ]),
        .executableTarget(name: "SpeechRuntimeDaemon", dependencies: ["SpeechRuntimeCore"]),
        .executableTarget(name: "SRCLI", dependencies: [
            "SpeechRuntimeCore",
            .product(name: "SpeechTextTools", package: "text-tools"),
        ]),
        .testTarget(name: "SpeechRuntimeCoreTests", dependencies: ["SpeechRuntimeCore",
            .product(name: "SpeechTextTools", package: "text-tools")]),
        .testTarget(name: "SRCLITests", dependencies: [
            "SRCLI",
            .product(name: "SpeechTextTools", package: "text-tools"),
        ]),
    ],
    swiftLanguageModes: [.v5]
)
