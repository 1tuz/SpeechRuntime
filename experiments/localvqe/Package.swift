// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "LocalVQESpike",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "localvqe-spike", targets: ["LocalVQESpike"]),
    ],
    dependencies: [
        .package(
            url: "https://github.com/FluidInference/FluidAudio.git",
            exact: "0.18.4",
            traits: []
        ),
    ],
    targets: [
        .executableTarget(
            name: "LocalVQESpike",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")]
        ),
    ]
)
