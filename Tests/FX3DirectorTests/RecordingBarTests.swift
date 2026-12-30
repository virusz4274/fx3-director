import Foundation
import Testing
@testable import FX3Director

@MainActor private func makeRecordingDirector() -> Director {
    let frames = FrameStore()
    return Director(camera: Camera(frames: frames, simulatedOnly: true), frames: frames)
}

@Test @MainActor func recordingBarSeparatesStreamingFromRecording() {
    let d = makeRecordingDirector()
    d.obs.state = .ready
    d.obs.streaming = true
    d.obs.seconds = 72
    var state = RecordingBarState(d)
    #expect(state.live && !state.stopping && !state.canRecord && !state.canTime)
    #expect(state.obsSeconds == 72 && state.cameraStart == nil)
    d.obs.recording = true
    state = RecordingBarState(d)
    #expect(state.live && state.action == "Stop OBS" && state.canRecord && !state.canTime)
    d.obs.commandInFlight = true
    #expect(!RecordingBarState(d).canRecord)
    d.obs.commandInFlight = false
    d.obs.recordingUnknown = true
    state = RecordingBarState(d)
    #expect(state.unknown && !state.canRecord && !state.canTime && !state.live)
    #expect(state.obsSeconds == nil && !state.canChooseCard && !state.canChooseOBS)
}

@Test @MainActor func recordingBarAllowsTimedMarkersAndExplicitOBSStop() {
    let d = makeRecordingDirector()
    d.obs.state = .ready
    d.obs.recording = true
    let state = RecordingBarState(d)
    #expect(state.action == "Stop OBS" && state.canRecord && state.canTime)
    #expect(state.timedAction == "Mark timed section")
    d.busy = "Recording"
    #expect(RecordingBarState(d).canRecord && !RecordingBarState(d).canTime)
    d.recorderBusy = true
    #expect(!RecordingBarState(d).canRecord)
}

@Test @MainActor func recordingBarProtectsCameraStopDuringTimedJob() async throws {
    let d = makeRecordingDirector()
    d.camera.startDemo()
    #expect(RecordingBarState(d).action == "Simulate take" && RecordingBarState(d).canRecord)
    d.busy = "Recording"
    let pending = RecordingBarState(d)
    #expect(!pending.stopping && pending.cameraStart == nil && !pending.canRecord)
    try await d.camera.startRecording()
    d.obs.state = .ready
    d.obs.recording = true
    let both = RecordingBarState(d)
    #expect(both.action == "Stop demo" && both.canRecord && !both.canTime)
    #expect(both.cameraStart != nil && both.obsSeconds != nil)
    try await d.camera.stopRecording()
    #expect(RecordingBarState(d).action == "Stop OBS")
    await d.camera.finish()
}

@Test @MainActor func recordingBarRespectsCameraRoutingAndDisconnectedOBS() async {
    let d = makeRecordingDirector()
    #expect(!RecordingBarState(d).canRecord)
    d.obs.state = .ready
    let sony = RecordingBarState(d)
    #expect(sony.destination == .obs && !sony.canChooseCard)
    await d.camera.select(.fuji, connect: false)
    let fuji = RecordingBarState(d)
    #expect(fuji.destination == .card && fuji.canChooseOBS)
    d.preferOBS = true
    #expect(RecordingBarState(d).action == "Record in OBS")
    d.obs.state = .off
    let disconnected = RecordingBarState(d)
    #expect(disconnected.destination == .obs && !disconnected.canRecord && disconnected.canChooseCard)
    d.obs.recordingUnknown = true
    let lost = RecordingBarState(d)
    #expect(lost.unknown && !lost.canRecord && !lost.canTime && !lost.canChooseCard)
    await d.camera.finish()
}

@Test func recordingBarTimecodeKeepsHoursAndClampsNegativeElapsedTime() {
    #expect(RecordingBarState.timecode(-1) == "00:00:00")
    #expect(RecordingBarState.timecode(3661) == "01:01:01")
    #expect(RecordingBarState.timecode(360000) == "100:00:00")
}

@Test @MainActor func manualDemoStopNeverReportsASavedClip() async throws {
    let d = makeRecordingDirector()
    d.camera.startDemo()
    d.toggleRecord()
    await d.task?.value
    try #require(d.camera.recording)
    d.toggleRecord()
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while d.notes.isEmpty && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(!d.camera.recording)
    #expect(d.notes.last?.text == "Demo ended. No video was saved.")
    await d.camera.finish()
}
