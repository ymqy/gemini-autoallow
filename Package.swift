// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "gemini-autoallow",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "GeminiAutoAllowCore", targets: ["GeminiAutoAllowCore"]),
        .executable(name: "gemini-autoallow", targets: ["gemini-autoallow"]),
        .executable(name: "ax-probe", targets: ["ax-probe"]),
    ],
    targets: [
        .target(name: "GeminiAutoAllowCore"),
        .executableTarget(name: "gemini-autoallow", dependencies: ["GeminiAutoAllowCore"]),
        .executableTarget(name: "ax-probe", dependencies: ["GeminiAutoAllowCore"]),
        .testTarget(name: "GeminiAutoAllowTests", dependencies: ["GeminiAutoAllowCore"]),
    ]
)
