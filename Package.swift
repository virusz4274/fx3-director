// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "FX3Director",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "StudioCore"),
        .target(name: "StudioBridge", dependencies: ["StudioCore"]),
        .executableTarget(name: "StudioMCP", dependencies: ["StudioBridge"]),
        .executableTarget(name: "FX3Director", dependencies: ["StudioCore", "StudioBridge"]),
        .testTarget(name: "StudioBridgeTests", dependencies: ["StudioBridge"]),
        .testTarget(name: "StudioMCPTests", dependencies: ["StudioMCP", "StudioBridge"]),
        .testTarget(name: "StudioCoreTests", dependencies: ["StudioCore"]),
        .testTarget(name: "FX3DirectorTests", dependencies: ["FX3Director", "StudioCore", "StudioBridge", "StudioMCP"])
    ]
)
