import Foundation
import CoreGraphics
import StudioCore

/// A queued edit can lose its approval during preview shutdown or descriptor reads.
/// Keep this check with the request until the driver sends its first mutating command.
typealias CameraWriteCheck = @MainActor () throws -> Void

/// A driver supplies only settings available in the current camera mode.
struct CameraReadout: Identifiable, Equatable {
    let id: String
    let title: String
    let value: String
    var choices: [String] = []
    /// A menu captured before a reconnect may be identical to the new menu.
    var session: UUID?
}

@MainActor protocol CameraStream: AnyObject {
    var active: Bool { get }
    func start() async throws
    func next() async throws -> CGImage?
    func stop() async throws
}

@MainActor protocol CameraMovieObserver {
    func elapsed() async throws -> Int
    func reconcile() async throws -> Int
}

extension CameraMovieObserver {
    func reconcile() async throws -> Int { try await elapsed() }
}

@MainActor protocol CameraMovie: CameraMovieObserver {
    func available() async throws -> Bool
    func start() async throws -> Int
    func stop() async throws
}

@MainActor protocol TetherCamera: AnyObject {
    var localIdentity: String? { get }
    var observation: (any CameraMovieObserver)? { get }
    var movie: (any CameraMovie)? { get }
    /// Live control permission when reported alongside the movie tally.
    var liveMoviePermission: Bool? { get }
    var preview: (any CameraStream)? { get }
    func open() async throws
    func readings() async throws -> [CameraReadout]
    func set(_ field: CameraReadout, to requested: String) async throws -> String
    func set(_ field: CameraReadout, to requested: String, onSend: CameraWriteCheck?) async throws -> String
    func close() async throws
}

extension TetherCamera {
    var localIdentity: String? { nil }
    var observation: (any CameraMovieObserver)? { movie }
    var movie: (any CameraMovie)? { nil }
    var liveMoviePermission: Bool? { nil }
    var preview: (any CameraStream)? { nil }

    func set(_ field: CameraReadout, to requested: String) async throws -> String {
        throw TetherError("This setting is read-only.")
    }

    // Drivers that wait for further preflight reads must override this overload.
    func set(_ field: CameraReadout, to requested: String, onSend: CameraWriteCheck?) async throws -> String {
        try onSend?()
        return try await set(field, to: requested)
    }
}

struct TetherModel {
    let name: String
    let setup: String
    let make: @MainActor () -> any TetherCamera
    var usesUSB = false
    var pausesPreviewForTake = true
    var pausesPreviewForEdits = true
    var refreshInterval: Duration = .seconds(1)
}

/// Keep one physical USB controller active process-wide, including while
/// changing providers. Only the owner can return its lease after a close.
@MainActor final class USBCameraLease {
    private static var registry = CameraRegistry()
    private let session: SessionID

    init(device: DeviceID) throws {
        do { session = try Self.registry.reserve(device) }
        catch { throw CameraError("Another camera session is open or still closing. Check USB before reconnecting.") }
    }

    func release() { Self.registry.release(session) }
}
