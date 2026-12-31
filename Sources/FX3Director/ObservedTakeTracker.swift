import Foundation
import StudioCore

/// Converts only a known idle-to-recording transition into evidence. It never
/// sends recorder commands, assumes an already-rolling connection is new, or
/// re-adopts a take after losing its identity. Polling can miss short takes.
struct ObservedTakeTracker {
    struct Selection {
        let id: UUID
        let title: String
    }

    private enum State {
        case unqualified
        case idle(RecordingRoute)
        case ignored
        case active(TakeCoordinator)
    }

    private var state: State = .unqualified

    var active: TakeCoordinator? {
        if case .active(let take) = state { return take }
        return nil
    }

    /// `blocked` is only an observation interlock; it never disables Stop.
    /// Reset an idle baseline while a command is in flight so its own start
    /// cannot later be mistaken for a start on the body or in OBS.
    mutating func observe(_ current: RecordingRoute?, blocked: Bool, owned: Bool,
                          selection: Selection?, at time: Date) -> TakeRecord? {
        if blocked {
            if case .idle = state { state = .unqualified }
            return nil
        }
        guard let current else {
            if case .active(var take) = state {
                take.finishExternalObservation(nil, at: time)
                state = .unqualified
                return take.record
            }
            state = .unqualified
            return nil
        }

        switch state {
        case .unqualified, .ignored:
            state = current.since == nil ? .idle(current) : .ignored
            return nil
        case .idle(let prior):
            guard current.since != nil else { state = .idle(current); return nil }
            guard prior.sameRecorder(as: current), prior.camera == current.camera, !owned,
                  let selection,
                  let take = try? TakeCoordinator.observingExternal(current, shotID: selection.id,
                                                                    title: selection.title, at: time) else {
                state = .ignored
                return nil
            }
            state = .active(take)
            return take.record
        case .active(var take):
            guard !take.stillRecording(current) else { return nil }
            take.finishExternalObservation(current, at: time)
            state = current.since == nil ? .idle(current) : .ignored
            return take.record
        }
    }
}
