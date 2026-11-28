// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SREnhance",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "SREnhanceCore", targets: ["SREnhanceCore"]),
        .executable(name: "sr-enhance", targets: ["SREnhance"]),
    ],
    dependencies: [
        .package(
            url: "https://github.com/FluidInference/FluidAudio.git",
            exact: "0.18.4",
            traits: []
        ),
    ],
    targets: [
        // Pure protocol/pinning logic: Foundation + CryptoKit only.
        .target(name: "SREnhanceCore"),
        .executableTarget(
            name: "SREnhance",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
                .target(name: "SREnhanceCore"),
            ]
        ),
        .testTarget(
            name: "SREnhanceCoreTests",
            dependencies: [.target(name: "SREnhanceCore")]
        ),
    ],
    swiftLanguageModes: [.v5]
)
