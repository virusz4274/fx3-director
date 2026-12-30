import Foundation

/// Stable concepts are shared across providers. Provider-specific choices keep
/// their opaque token, e.g. a film simulation is never a Sony picture profile.
public enum CameraValue: Equatable, Sendable {
    case auto, iso(Int), kelvin(Int), aperture(Double), exposureEV(Double)
    case shutter(numerator: Int, denominator: Int)
    case choice(String)
}

public struct CameraOption: Equatable, Sendable {
    public let token: String
    public let value: CameraValue

    public init(token: String, value: CameraValue) {
        self.token = token
        self.value = value
    }
}

public struct CameraField: Equatable, Sendable {
    public let key: String
    public let reading: CameraOption?
    public let choices: [CameraOption]
    public let lockReason: String?

    public init(key: String, reading: CameraOption?, choices: [CameraOption] = [], lockReason: String? = nil) {
        self.key = key
        self.reading = reading
        self.choices = choices
        self.lockReason = lockReason
    }

    public func resolve(_ request: CameraValue) throws -> CameraOption {
        guard lockReason == nil, !choices.isEmpty else { throw CameraCommandError.readOnly }
        let exact = choices.filter { $0.value == request }
        guard exact.count == 1, let result = exact.first,
              choices.filter({ $0.token == result.token }).count == 1
        else { throw CameraCommandError.unsupportedChoice }
        return result
    }
}

public enum CameraCommandError: LocalizedError, Equatable, Sendable {
    case stale, readOnly, busy, unsupportedChoice, recordingLocked, unconfirmed

    public var errorDescription: String? {
        switch self {
        case .stale: return "The camera session or settings changed. Choose again."
        case .readOnly: return "This setting is read-only in the current camera mode."
        case .busy: return "Another camera session is active."
        case .unsupportedChoice: return "The camera did not offer that exact value."
        case .recordingLocked: return "Check recording before changing the camera."
        case .unconfirmed: return "The camera did not confirm the requested change."
        }
    }
}

/// A command is only valid for the session and capability revision that offered
/// it. The driver must also verify its current state immediately before writing.
public struct CameraSnapshot: Equatable, Sendable {
    public let session: SessionID
    public let revision: UInt64
    public let fields: [CameraField]
    public let locked: Bool

    public init(session: SessionID, revision: UInt64, fields: [CameraField], locked: Bool) {
        self.session = session
        self.revision = revision
        self.fields = fields
        self.locked = locked
    }

    public func request(key: String, value: CameraValue) throws -> CameraEdit {
        guard !locked else { throw CameraCommandError.recordingLocked }
        let matches = fields.filter { $0.key == key }
        guard matches.count == 1, let field = matches.first else { throw CameraCommandError.unsupportedChoice }
        return CameraEdit(session: session, revision: revision, key: key,
                          expected: field.reading, target: try field.resolve(value))
    }

    public func validate(_ edit: CameraEdit) throws {
        guard session == edit.session, revision == edit.revision,
              try request(key: edit.key, value: edit.target.value) == edit
        else { throw CameraCommandError.stale }
    }
}

public struct CameraEdit: Equatable, Sendable {
    public let session: SessionID
    public let revision: UInt64
    public let key: String
    public let expected: CameraOption?
    public let target: CameraOption
}

@MainActor public protocol CameraReader: AnyObject {
    var cameraSnapshot: CameraSnapshot { get }
}

@MainActor public protocol CameraWriter: CameraReader {
    @discardableResult func apply(_ edit: CameraEdit) async throws -> CameraOption
}

/// The first release has one active camera across all USB backends. A port or
/// name alone cannot establish that two routes refer to different bodies.
public struct CameraRegistry: Sendable {
    public private(set) var active: SessionID?
    private var generation: UInt64 = 0

    public init() {}

    public mutating func reserve(_ device: DeviceID) throws -> SessionID {
        guard active == nil else { throw CameraCommandError.busy }
        generation &+= 1
        let session = SessionID(device: device, generation: generation)
        active = session
        return session
    }

    public mutating func release(_ session: SessionID) {
        if active == session { active = nil }
    }
}
