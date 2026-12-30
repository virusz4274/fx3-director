// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "StudioGPhoto",
    platforms: [.macOS(.v14)],
    targets: [
        .systemLibrary(name: "CGPhoto", pkgConfig: "libgphoto2"),
        .executableTarget(name: "StudioGPhoto", dependencies: ["CGPhoto"])
    ]
)
