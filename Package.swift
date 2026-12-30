// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "FX3Director",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "StudioCore"),
        .executableTarget(name: "FX3Director", dependencies: ["StudioCore"]),
        .testTarget(name: "StudioCoreTests", dependencies: ["StudioCore"]),
        .testTarget(name: "FX3DirectorTests", dependencies: ["FX3Director", "StudioCore"])
    ]
)
