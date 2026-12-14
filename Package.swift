// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "WhisperMac",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "WhisperMac", targets: ["WhisperMac"]),
        .library(name: "WhisperMacCore", targets: ["WhisperMacCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", from: "0.18.0"),
    ],
    targets: [
        .target(
            name: "WhisperMacCore",
            dependencies: [.product(name: "WhisperKit", package: "WhisperKit")]
        ),
        .executableTarget(name: "WhisperMac", dependencies: ["WhisperMacCore"]),
        .testTarget(name: "WhisperMacCoreTests", dependencies: ["WhisperMacCore"]),
    ]
)
