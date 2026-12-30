import Foundation
import CoreGraphics

/// A driver supplies only settings available in the current camera mode.
struct CameraReadout: Identifiable, Equatable {
    let id: String
    let title: String
    let value: String
    var choices: [String] = []
}

@MainActor protocol CameraStream: AnyObject {
    var active: Bool { get }
    func start() async throws
    func next() async throws -> CGImage?
    func stop() async throws
}

@MainActor protocol CameraMovie {
    func elapsed() async throws -> Int
    func available() async throws -> Bool
    func start() async throws -> Int
    func stop() async throws
}

@MainActor protocol TetherCamera: AnyObject {
    var movie: (any CameraMovie)? { get }
    var preview: (any CameraStream)? { get }
    func open() async throws
    func readings() async throws -> [CameraReadout]
    func set(_ field: CameraReadout, to requested: String) async throws -> String
    func close() async throws
}

extension TetherCamera {
    var movie: (any CameraMovie)? { nil }
    var preview: (any CameraStream)? { nil }

    func set(_ field: CameraReadout, to requested: String) async throws -> String {
        throw TetherError("This setting is read-only.")
    }
}

struct TetherEdit {
    let field: CameraReadout
    let target: String
}

struct TetherModel {
    let name: String
    let setup: String
    let make: @MainActor () -> any TetherCamera
}
