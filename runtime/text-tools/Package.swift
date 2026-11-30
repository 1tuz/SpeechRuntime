// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SpeechTextTools",
    platforms: [.macOS(.v15)],
    products: [.library(name: "SpeechTextTools", targets: ["SpeechTextTools"])],
    targets: [
        .target(name: "SpeechTextTools"),
        .testTarget(name: "SpeechTextToolsTests", dependencies: [.target(name: "SpeechTextTools")]),
    ],
    swiftLanguageModes: [.v5]
)
