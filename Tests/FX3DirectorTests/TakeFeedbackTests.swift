import Foundation
import StudioCore
import Testing
@testable import FX3Director

@MainActor private func feedbackDirector() -> Director {
    let frames = FrameStore()
    let director = Director(camera: Camera(frames: frames, simulatedOnly: true), frames: frames)
    director.speak = false
    return director
}

@Test @MainActor func markerFeedbackTracksOnlyTheOriginalOBSRecording() throws {
    let d = feedbackDirector()
    d.obs.state = .ready
    d.obs.recording = true
    let route = RecordingRoute(destination: .obs, camera: d.camera.sessionID, recorder: d.obs.sessionID,
                               format: d.obs.format.rawValue, since: d.obs.recordingSince)
    var take = TakeCoordinator(route: route, owner: .timed, shotID: nil, title: "Marker")
    let start = try take.arm(current: route, cancelled: false)
    try take.confirm(route, at: Date(), offset: 123)
    let stop = try take.requestStop(route, at: Date())
    #expect(!start && !stop)
    d.reportTakeResult(take)
    let result = try #require(d.activityNote)
    #expect(result.text == "Timed section marked in OBS at 123s.")
    #expect(d.obs.recording)
    d.obs.recordingUnknown = true
    #expect(d.activityNote == nil)
    d.obs.recordingUnknown = false
    d.obs.recording = false
    #expect(d.activityNote == nil)
    d.obs.recording = true
    d.obs.recordingSince = Date(timeIntervalSince1970: 1)
    #expect(d.activityNote == nil)
    #expect(d.notes.last?.id == result.id)
}

@Test @MainActor func earlyTimedStopReportsOnceAndSurvivesReview() async throws {
    let d = feedbackDirector()
    d.camera.startDemo()
    let id = d.camera.sessionID
    func route(_ since: Date?) -> RecordingRoute {
        .init(destination: .card, camera: id, recorder: id, format: "", since: since)
    }
    var take = TakeCoordinator(route: route(nil), owner: .timed, shotID: nil, title: "Test")
    _ = try take.arm(current: route(nil), cancelled: false)
    try await d.camera.startRecording()
    try take.confirm(route(d.camera.recordingSince), at: Date(), offset: nil)
    d.runningTake = take
    await d.cleanupTimedTake()
    await d.cleanupTimedTake()
    #expect(!d.camera.recording && d.runningTake == nil)
    #expect(d.notes.count == 1)
    let result = try #require(d.activityNote)
    #expect(result.text == "Demo ended. No video was saved.")
    d.busy = "Reviewing the take"
    d.say(.director, "Review returned.")
    #expect(d.activityNote?.id == result.id)
    d.say(.problem, "Check the camera.")
    #expect(d.activityNote?.kind == .problem)
    await d.camera.finish()
}

@Test @MainActor func manualTakeEndingOnBodyReportsOnlyVerifiedIdle() async throws {
    let d = feedbackDirector()
    d.camera.startDemo()
    d.toggleRecord()
    await d.task?.value
    try #require(d.camera.recording)
    try await d.camera.stopRecording()
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while d.manualTake != nil && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(d.manualTake == nil && !d.camera.recording)
    #expect(d.activityNote?.text == "Demo ended. No video was saved.")
    d.toggleRecord()
    await d.task?.value
    #expect(d.activityNote == nil && d.camera.recording)
    d.takeMonitor?.cancel()
    try await d.camera.stopRecording()
    await d.camera.finish()
}

@Test @MainActor func unconfirmedTakeDoesNotReportAStopOrTouchAReplacement() async throws {
    let d = feedbackDirector()
    d.camera.startDemo()
    let id = d.camera.sessionID
    let prior = RecordingRoute(destination: .card, camera: id, recorder: id, format: "", since: nil)
    var take = TakeCoordinator(route: prior, owner: .timed, shotID: nil, title: "Test")
    _ = try take.arm(current: prior, cancelled: false)
    try take.confirm(.init(destination: .card, camera: id, recorder: id, format: "",
                           since: Date(timeIntervalSince1970: 1)), at: Date(), offset: nil)
    try await d.camera.startRecording()
    d.runningTake = take
    await d.cleanupTimedTake()
    #expect(d.camera.recording && d.activityNote?.kind == .problem)
    #expect(d.takeFeedback == nil)
    try await d.camera.stopRecording()
    await d.camera.finish()
    d.runningTake = take
    await d.cleanupTimedTake()
    #expect(d.activityNote?.kind == .problem)
    #expect(d.takeFeedback == nil)
}
