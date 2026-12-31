import Foundation

/// Identity and evidence supplied by an adapter. Joining a continuous OBS file
/// records a local section without adding an OBS marker or owning the file.
public struct RecordingRoute: Equatable, Sendable {
    public enum Destination: String, Codable, Sendable { case card, obs }
    public let destination: Destination
    public let camera: UUID
    public let recorder: UUID
    public let format: String
    public let since: Date?
    public init(destination: Destination, camera: UUID, recorder: UUID, format: String, since: Date?) {
        self.destination = destination
        self.camera = camera
        self.recorder = recorder
        self.format = format
        self.since = since
    }

    public func sameRecorder(as other: Self) -> Bool {
        destination == other.destination && recorder == other.recorder && format == other.format
    }
}

public struct TakeRecord: Codable, Equatable, Identifiable, Sendable {
    public enum Outcome: String, Codable, Sendable { case starting, recording, stopped, marked, cancelled, interrupted, unknown }
    public enum Owner: String, Codable, Sendable { case manual, timed, directed }
    public let id: UUID
    public let shotID: UUID?
    public let title: String
    public let owner: Owner
    public let destination: RecordingRoute.Destination
    /// A timed section may belong to a continuous app-started OBS file. This
    /// is explicit evidence, not inferred from overlapping timestamps.
    public let parentTakeID: UUID?
    /// Added for ordering attempts that never confirmed a recorder start.
    /// Older journals have no value and remain readable.
    public let created: Date?
    /// Identifies the shot's attempt-ledger generation, when one was reserved
    /// before this take. Older journals have no ledger generation.
    public let shotLedgerID: UUID?
    /// The app observed an idle-to-recording transition it did not start. The
    /// selected shot and started time are from first observation, not proof of
    /// what was selected when the recorder actually began. Absent in old logs.
    public let observedExternally: Bool?
    public fileprivate(set) var outcome: Outcome
    public fileprivate(set) var started: Date?
    public fileprivate(set) var ended: Date?
    public fileprivate(set) var offset: Int?
    public fileprivate(set) var outputPath: String?
    public var review: String?
    public var keep: Bool?
}

/// One instance per manual recording or timed section. The caller supplies
/// observed time so cancellation and delayed status can be tested without sleep.
public struct TakeCoordinator {
    public enum Failure: LocalizedError {
        case stale, uncertain, interrupted
        public var errorDescription: String? {
            switch self {
            case .stale: return "The recording destination changed. Check it and try again."
            case .uncertain: return "Recording status is uncertain. Check the recorder before continuing."
            case .interrupted: return "The original recording ended or changed. Check the take."
            }
        }
    }
    public enum Phase: Equatable { case countdown, starting, recording, stopping, finished, unknown }
    public let route: RecordingRoute
    public private(set) var record: TakeRecord
    public private(set) var phase = Phase.countdown
    private var observedStart: Date?

    public init(route: RecordingRoute, owner: TakeRecord.Owner, shotID: UUID?, title: String,
                parentTakeID: UUID? = nil, shotLedgerID: UUID? = nil) {
        self.route = route
        self.record = TakeRecord(id: UUID(), shotID: shotID, title: title, owner: owner,
                                 destination: route.destination, parentTakeID: parentTakeID,
                                 created: Date(), shotLedgerID: shotLedgerID, observedExternally: nil, outcome: .starting)
    }

    /// Create evidence for an already observed external recording without
    /// starting, stopping, reserving or otherwise commanding the recorder.
    public static func observingExternal(_ current: RecordingRoute, shotID: UUID, title: String,
                                         at time: Date) throws -> TakeCoordinator {
        guard current.since != nil else { throw Failure.stale }
        let idle = RecordingRoute(destination: current.destination, camera: current.camera,
                                  recorder: current.recorder, format: current.format, since: nil)
        var take = TakeCoordinator(route: idle, owner: .manual, shotID: shotID, title: title)
        take.record = TakeRecord(id: take.record.id, shotID: shotID, title: title, owner: .manual,
                                 destination: current.destination, parentTakeID: nil, created: take.record.created,
                                 shotLedgerID: nil, observedExternally: true, outcome: .starting)
        _ = try take.arm(current: idle, cancelled: false)
        try take.confirm(current, at: time, offset: nil)
        return take
    }

    /// A known idle observation confirms only that this recorder is no longer
    /// rolling. A lost, replaced or restarted recorder leaves the outcome unknown.
    public mutating func finishExternalObservation(_ current: RecordingRoute?, at time: Date) {
        guard record.observedExternally == true, phase == .recording else { return }
        if let current, route.sameRecorder(as: current), current.since == nil {
            complete(.stopped, at: time)
        } else {
            uncertain()
        }
    }

    /// Returns whether the recorder needs a start command.
    public mutating func arm(current: RecordingRoute?, cancelled: Bool) throws -> Bool {
        guard phase == .countdown else { throw Failure.stale }
        if cancelled { throw CancellationError() }
        guard current == route, route.since == nil || (route.destination == .obs && record.owner != .manual)
        else { throw Failure.stale }
        phase = .starting
        return route.since == nil
    }

    public mutating func confirm(_ current: RecordingRoute?, at time: Date, offset: Int?) throws {
        guard phase == .starting, let current, route.sameRecorder(as: current),
              let since = current.since, route.since == nil || route.since == since else {
            uncertain()
            throw Failure.uncertain
        }
        observedStart = since
        record.started = time
        record.offset = offset
        record.outcome = .recording
        phase = .recording
    }

    public func stillRecording(_ current: RecordingRoute?) -> Bool {
        guard phase == .recording, let current, route.sameRecorder(as: current) else { return false }
        return current.since == observedStart
    }

    /// Exactly one stop is allowed. A different take or a replaced recorder
    /// never receives a command, even if the original job is cancelled.
    public mutating func requestStop(_ current: RecordingRoute?, at time: Date, explicit: Bool = false, cancelled: Bool = false) throws -> Bool {
        guard phase == .recording else { throw Failure.stale }
        guard stillRecording(current) else {
            if let current, route.sameRecorder(as: current) {
                complete(.interrupted, at: time)
                throw Failure.interrupted
            }
            uncertain()
            throw Failure.uncertain
        }
        if route.destination == .obs && (!explicit || route.since != nil) {
            complete(cancelled ? .cancelled : .marked, at: time)
            return false
        }
        phase = .stopping
        return true
    }

    public mutating func confirmStop(_ current: RecordingRoute?, at time: Date, path: String? = nil, cancelled: Bool = false) throws {
        guard phase == .stopping, let current, route.sameRecorder(as: current), current.since == nil else {
            uncertain()
            throw Failure.uncertain
        }
        record.outputPath = path
        complete(cancelled ? .cancelled : .stopped, at: time)
    }

    public mutating func uncertain() {
        phase = .unknown
        record.outcome = .unknown
    }

    private mutating func complete(_ outcome: TakeRecord.Outcome, at time: Date) {
        record.ended = time
        record.outcome = outcome
        phase = .finished
    }
}
