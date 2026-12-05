// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "FluidDiarizationExperiment",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "diarization-fluid", targets: ["DiarizationFluid"])],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.17.7", traits: []),
    ],
    targets: [
        .executableTarget(name: "DiarizationFluid", dependencies: [
            .product(name: "FluidAudio", package: "FluidAudio"),
        ]),
    ]
)
