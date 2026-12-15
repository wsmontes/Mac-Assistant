// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MacAssistant",
    platforms: [.macOS("15.0")],
    products: [
        .executable(name: "MacAssistant", targets: ["MacAssistant"]),
        .executable(name: "assistant-mcp", targets: ["assistant-mcp"]),
        .library(name: "AssistantCore", targets: ["AssistantCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", from: "0.18.0"),
    ],
    targets: [
        .target(
            name: "AssistantCore",
            dependencies: [.product(name: "WhisperKit", package: "WhisperKit")],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .executableTarget(name: "MacAssistant", dependencies: ["AssistantCore"]),
        // Tool server the assistant (OMP) talks to over MCP. Runs as its own process, inside the app bundle.
        .executableTarget(name: "assistant-mcp", dependencies: ["AssistantCore"], path: "Sources/AssistantMCP"),
        .testTarget(name: "AssistantCoreTests", dependencies: ["AssistantCore"]),
    ]
)
