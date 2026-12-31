import Foundation
import StudioCore
import Testing
@testable import FX3Director

private struct ObservationFixture {
    let camera = UUID(), recorder = UUID(), shot = UUID(), otherShot = UUID()
    let start = Date(timeIntervalSince1970: 10_000)

    func route(_ since: Date?, recorder: UUID? = nil,
               destination: RecordingRoute.Destination = .card) -> RecordingRoute {
        .init(destination: destination, camera: camera, recorder: recorder ?? self.recorder,
              format: destination == .obs ? "fixture" : "", since: since)
    }

    var selected: ObservedTakeTracker.Selection { .init(id: shot, title: "First") }
    var other: ObservedTakeTracker.Selection { .init(id: otherShot, title: "Second") }
}

@Test func externallyObservedTakeCapturesFirstSelectionAndConfirmedStop() throws {
    let f = ObservationFixture()
    var tracker = ObservedTakeTracker()
    #expect(tracker.observe(f.route(nil), blocked: false, owned: false, selection: f.selected, at: f.start) == nil)
    let observedAt = f.start.addingTimeInterval(3)
    let startEvent = tracker.observe(f.route(f.start), blocked: false, owned: false,
                                     selection: f.selected, at: observedAt)
    let first = try #require(startEvent)
    #expect(first.shotID == f.shot && first.title == "First" && first.observedExternally == true)
    #expect(first.started == observedAt && first.outcome == .recording && first.shotLedgerID == nil)
    #expect(tracker.observe(f.route(f.start), blocked: false, owned: false,
                            selection: f.other, at: observedAt.addingTimeInterval(1)) == nil)
    let endEvent = tracker.observe(f.route(nil), blocked: false, owned: false,
                                   selection: f.other, at: observedAt.addingTimeInterval(4))
    let finished = try #require(endEvent)
    #expect(finished.id == first.id && finished.shotID == f.shot && finished.outcome == .stopped)
    let nextEvent = tracker.observe(f.route(f.start.addingTimeInterval(10)), blocked: false, owned: false,
                                    selection: f.other, at: observedAt.addingTimeInterval(10))
    let next = try #require(nextEvent)
    #expect(next.id != first.id && next.shotID == f.otherShot && next.outcome == .recording)
}

@Test func externalObservationDoesNotAdoptAlreadyRollingOrReconnectAsANewTake() throws {
    let f = ObservationFixture()
    var tracker = ObservedTakeTracker()
    #expect(tracker.observe(f.route(f.start), blocked: false, owned: false, selection: f.selected, at: f.start) == nil)
    #expect(tracker.observe(nil, blocked: false, owned: false, selection: f.selected, at: f.start) == nil)
    #expect(tracker.observe(f.route(f.start, recorder: UUID()), blocked: false, owned: false,
                            selection: f.selected, at: f.start) == nil)
    let newRecorder = UUID()
    #expect(tracker.observe(f.route(nil, recorder: newRecorder), blocked: false, owned: false,
                            selection: f.selected, at: f.start) == nil)
    let startEvent = tracker.observe(f.route(f.start, recorder: newRecorder), blocked: false, owned: false,
                                     selection: f.selected, at: f.start)
    let first = try #require(startEvent)
    let lostEvent = tracker.observe(nil, blocked: false, owned: false,
                                    selection: f.selected, at: f.start.addingTimeInterval(1))
    let lost = try #require(lostEvent)
    #expect(lost.id == first.id && lost.outcome == .unknown)
    #expect(tracker.observe(f.route(f.start, recorder: UUID()), blocked: false, owned: false,
                            selection: f.selected, at: f.start.addingTimeInterval(2)) == nil)
    #expect(tracker.active == nil)
}

@Test func externalObservationTreatsReplacedRecordingAsUnknown() throws {
    let f = ObservationFixture()
    var tracker = ObservedTakeTracker()
    _ = tracker.observe(f.route(nil), blocked: false, owned: false, selection: f.selected, at: f.start)
    let startEvent = tracker.observe(f.route(f.start), blocked: false, owned: false,
                                     selection: f.selected, at: f.start)
    let first = try #require(startEvent)
    let replacement = f.route(f.start.addingTimeInterval(20))
    let lostEvent = tracker.observe(replacement, blocked: false, owned: false,
                                    selection: f.other, at: f.start.addingTimeInterval(21))
    let lost = try #require(lostEvent)
    #expect(lost.id == first.id && lost.outcome == .unknown && lost.shotID == f.shot)
    #expect(tracker.observe(replacement, blocked: false, owned: false, selection: f.other, at: f.start) == nil)
    #expect(tracker.active == nil)
}

@Test func externalObservationNeverAdoptsAppOwnedOrUnqualifiedStarts() throws {
    let f = ObservationFixture()
    var tracker = ObservedTakeTracker()
    _ = tracker.observe(f.route(nil), blocked: false, owned: false, selection: f.selected, at: f.start)
    #expect(tracker.observe(f.route(nil), blocked: true, owned: false, selection: f.selected, at: f.start) == nil)
    #expect(tracker.observe(f.route(f.start), blocked: false, owned: true, selection: f.selected, at: f.start) == nil)
    #expect(tracker.observe(f.route(f.start), blocked: false, owned: false, selection: f.selected, at: f.start) == nil)
    _ = tracker.observe(f.route(nil), blocked: false, owned: false, selection: nil, at: f.start)
    #expect(tracker.observe(f.route(f.start), blocked: false, owned: false, selection: nil, at: f.start) == nil)
    #expect(tracker.observe(f.route(f.start), blocked: false, owned: false, selection: f.selected, at: f.start) == nil)
    _ = tracker.observe(f.route(nil), blocked: false, owned: false, selection: f.selected, at: f.start)
    let startEvent = tracker.observe(f.route(f.start), blocked: false, owned: false,
                                     selection: f.selected, at: f.start)
    let external = try #require(startEvent)
    #expect(tracker.observe(nil, blocked: true, owned: false, selection: f.selected, at: f.start) == nil)
    #expect(tracker.active?.record.id == external.id)
    let endEvent = tracker.observe(f.route(nil), blocked: false, owned: false,
                                   selection: f.selected, at: f.start.addingTimeInterval(3))
    let finished = try #require(endEvent)
    #expect(finished.id == external.id && finished.outcome == .stopped)
}

@Test @MainActor func observedOBSParentLinksOnlyTheSameContinuousFile() throws {
    let frames = FrameStore()
    let camera = Camera(frames: frames, simulatedOnly: true)
    let obs = OBS { _, _ in throw CameraError("Unexpected OBS command in observation fixture") }
    let defaults = UserDefaults(suiteName: "ObservedOBSTake.\(UUID())")!
    let d = Director(camera: camera, frames: frames, obs: obs, defaults: defaults,
                     directory: TestScratch.parent.appendingPathComponent(UUID().uuidString))
    let shot = Shot(title: "OBS shot", line: "", framing: "", light: "", seconds: 3)
    d.script = Script(title: "Plan", look: "", shots: [shot])
    obs.state = .ready
    d.observeExternalTakes()
    obs.recording = true
    d.observeExternalTakes()
    let parent = try #require(d.observedOBSTake.active)
    let route = RecordingRoute(destination: .obs, camera: camera.sessionID, recorder: obs.sessionID,
                               format: obs.format.rawValue, since: obs.recordingSince)
    #expect(d.continuousOBSParent(for: route) == parent.record.id)
    let other = RecordingRoute(destination: .obs, camera: route.camera, recorder: UUID(),
                               format: route.format, since: route.since)
    #expect(d.continuousOBSParent(for: other) == nil)

    var section = TakeCoordinator(route: route, owner: .timed, shotID: shot.id, title: shot.title,
                                  parentTakeID: d.continuousOBSParent(for: route))
    _ = try section.arm(current: route, cancelled: false)
    try section.confirm(route, at: Date(), offset: 0)
    _ = try section.requestStop(route, at: Date())
    d.recordAttempt(section.record)
    #expect(d.attempts(for: shot.id).first { $0.id == parent.record.id }?.countsAsAttempt == false)
    #expect(d.attempts(for: shot.id).first { $0.id == section.record.id }?.countsAsAttempt == true)
    #expect(d.takeCount(for: shot.id) == 1 && d.takeCountIsUncertain(for: shot.id))
    #expect(obs.recording) // No OBS request or marker was sent.
}

@Test @MainActor func observedExternalTakeDoesNotConsumeAnOlderAggregate() {
    let frames = FrameStore()
    let camera = Camera(frames: frames, simulatedOnly: true)
    let obs = OBS { _, _ in throw CameraError("Unexpected OBS command in observation fixture") }
    let defaults = UserDefaults(suiteName: "ObservedLegacyTake.\(UUID())")!
    let d = Director(camera: camera, frames: frames, obs: obs, defaults: defaults,
                     directory: TestScratch.parent.appendingPathComponent(UUID().uuidString))
    var shot = Shot(title: "Old shot", line: "", framing: "", light: "", seconds: 3)
    shot.takes = 3
    d.script = Script(title: "Plan", look: "", shots: [shot])
    obs.state = .ready
    d.observeExternalTakes()
    obs.recording = true
    d.observeExternalTakes()
    obs.recording = false
    d.observeExternalTakes()
    #expect(d.attempts(for: shot.id).first?.outcome == .stopped)
    #expect(d.legacyUnloggedTakeCount(for: shot.id) == 3)
    #expect(d.takeCount(for: shot.id) == 4 && d.takeCountIsUncertain(for: shot.id))
}
