// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "WhisperMac",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "WhisperMac", targets: ["WhisperMac"]),
        .executable(name: "whispermac-mcp", targets: ["whispermac-mcp"]),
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
        // Tool server the assistant (OMP) talks to over MCP. Runs as its own process, inside the app bundle.
        .executableTarget(name: "whispermac-mcp", dependencies: ["WhisperMacCore"], path: "Sources/WhisperMacMCP"),
        .testTarget(name: "WhisperMacCoreTests", dependencies: ["WhisperMacCore"]),
    ]
)
