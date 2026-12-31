import Foundation
import Testing
import StudioCore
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

@Test @MainActor func recordingClockClearsControlsAndCentresWhenThereIsRoom() {
    let groups: [(CGFloat, CGFloat, CGFloat)] = [(144, 268, 112), (282, 268, 74), (86, 315, 125)]
    for (leading, trailing, clock) in groups {
        let minimum = leading + trailing + clock + 20
        for width in stride(from: minimum, through: 1250, by: 8) {
            let x = RecordingRow.clockCenter(width: width, leading: leading, trailing: trailing, clock: clock)
            #expect(x - clock / 2 >= leading + 10)
            #expect(x + clock / 2 <= width - trailing - 10)
            if width >= 2 * max(leading, trailing) + clock + 64 {
                #expect(x == width / 2)
            }
        }
    }
}

@Test @MainActor func narrowRecordingLayoutKeepsStopInsideBelowMinimumWidths() {
    // Heights model wrapped labels, including a separate Stop OBS row in the
    // second case. The first row is the reachable Stop in each arrangement.
    let cases: [(idealWidths: [CGFloat], heights: [CGFloat], compactMinimum: CGFloat)] = [
        ([150, 215, 145, 180, 230], [36, 52, 58, 38, 48], 150 + 215 + 145 + 20),
        ([120, 150, 215, 145, 180, 230], [36, 36, 52, 58, 38, 48], 120 + 150 + 215 + 145 + 28)
    ]
    for example in cases {
        #expect(NarrowRecordingLayout.fittedWidth(proposal: nil, idealWidths: example.idealWidths) == 230)
        for width in stride(from: CGFloat(128), through: example.compactMinimum - 1, by: 31) {
            let fitted = NarrowRecordingLayout.fittedWidth(proposal: width, idealWidths: example.idealWidths)
            let frames = NarrowRecordingLayout.rowFrames(width: fitted, heights: example.heights, gap: 8)
            #expect(fitted == width && frames.count == example.heights.count)
            #expect(frames[0].minX == 0 && frames[0].maxX == width)
            for index in frames.indices {
                #expect(frames[index].minX >= 0 && frames[index].maxX <= width)
                #expect(frames[index].height == example.heights[index])
                if index > 0 { #expect(frames[index].minY == frames[index - 1].maxY + 8) }
            }
        }
    }
    #expect(NarrowRecordingLayout.fittedWidth(proposal: 0, idealWidths: [215, 150]) == 0)
    #expect(NarrowRecordingLayout.rowFrames(width: 0, heights: [], gap: 8).isEmpty)
}

@Test @MainActor func timedHelpExplainsTheCountdownAndExtraSeconds() throws {
    let d = makeRecordingDirector()
    let initial = RecordingBarState(d)
    let standard = initial.timedHelp
    #expect(initial.timingSummary == "5s countdown · 17s take total")
    #expect(initial.timedEffect == "Timer stops camera after take")
    #expect(standard.contains("5-second countdown"))
    #expect(standard.contains("15 seconds for the shot plus 2 extra seconds"))
    #expect(standard.contains("17 seconds total"))
    let shot = try JSONDecoder().decode(Shot.self, from: Data(
        #"{"title":"Test","line":"","framing":"","light":"","seconds":8}"#.utf8))
    d.script = Script(title: "Test", look: "", shots: [shot])
    d.obs.state = .ready
    d.obs.recording = true
    let section = RecordingBarState(d)
    let marker = section.timedHelp
    #expect(section.timingSummary == "5s countdown · 10s section total")
    #expect(section.timedEffect == "OBS keeps recording")
    #expect(marker.contains("8 seconds for the shot plus 2 extra seconds"))
    #expect(marker.contains("10 seconds total") && marker.contains("OBS keeps recording"))
}

@Test @MainActor func recordingBarNamesTheActualDestinationAndTimedOutcome() async throws {
    let d = makeRecordingDirector()
    let card = RecordingBarState(d)
    #expect(card.destination == .card && card.destinationLabel == "Camera card")
    #expect(card.timedEffect == "Timer stops camera after take")

    d.camera.startDemo()
    let demo = RecordingBarState(d)
    #expect(demo.destination == .simulation && demo.destinationLabel == "Demo · No video saved")
    #expect(demo.action == "Simulate take" && demo.timedEffect == "Demo ends after take · No video saved")
    #expect(demo.timedHelp.contains("No video is saved"))

    // A simulated camera does not make an independently rolling OBS file a demo.
    try await d.camera.startRecording()
    d.obs.state = .ready
    d.obs.recording = true
    let both = RecordingBarState(d)
    #expect(both.destination == .simulation && both.otherOBSRecording && both.action == "Stop demo")
    try await d.camera.stopRecording()
    let rolling = RecordingBarState(d)
    #expect(rolling.demoCamera && rolling.destination == .obs && rolling.destinationLabel == "OBS")
    #expect(rolling.action == "Stop OBS" && rolling.timedAction == "Mark timed section")
    #expect(rolling.timedEffect == "OBS keeps recording")
    d.obs.recording = false
    d.preferOBS = true
    let startOBS = RecordingBarState(d)
    #expect(startOBS.action == "Record in OBS" && startOBS.timedAction == "Timed take")
    #expect(startOBS.timedEffect == "OBS keeps recording")
    await d.camera.finish()
}

@Test @MainActor func recordingBarNamesPhoneDestinationWithoutConnecting() async {
    let d = makeRecordingDirector()
    let model = TetherModel(name: "Fixture", setup: "", make: { DemoTetherCamera() })
    let phone = CameraSource(id: CameraSource.blackmagic.id, name: "Fixture phone", model: model, supportsDemo: true)
    await d.camera.select(phone, connect: false)
    let state = RecordingBarState(d)
    #expect(state.destination == .phone && state.destinationLabel == "Phone")
    #expect(state.action == "Record on phone" && state.timedEffect == "Timer stops phone after take")
    await d.camera.finish()
}

@Test @MainActor func recordingBarDistinguishesPendingAndConfirmedRecording() async throws {
    let d = makeRecordingDirector()
    d.camera.startDemo()
    #expect(RecordingBarState(d).phase == .idle)
    d.busy = "Starting"
    d.recorderBusy = true
    var state = RecordingBarState(d)
    #expect(state.phase == .starting && state.status.hasPrefix("Starting"))
    #expect(state.cameraStart == nil && !state.canRecord)

    // A driver can publish a new tally while its start command is still being verified.
    try await d.camera.startRecording()
    state = RecordingBarState(d)
    #expect(state.phase == .starting && state.cameraStart == nil)
    d.busy = "Recording"
    state = RecordingBarState(d)
    #expect(state.phase == .checking && state.cameraStart == nil)

    d.recorderBusy = false
    d.busy = nil
    state = RecordingBarState(d)
    #expect(state.phase == .recording && state.status == "Simulating take" && state.cameraStart != nil)
    d.recorderBusy = true
    state = RecordingBarState(d)
    #expect(state.phase == .stopping && state.status.hasPrefix("Stopping") && state.cameraStart == nil)
    d.recorderBusy = false
    try await d.camera.stopRecording()
    await d.camera.finish()
}

@Test @MainActor func recordingBarReportsUnknownOBSAndWaitsForConfirmation() {
    let d = makeRecordingDirector()
    d.obs.state = .ready
    d.obs.recording = true
    d.obs.seconds = 42
    #expect(RecordingBarState(d).phase == .recording)
    d.obs.recordingUnknown = true
    d.obs.commandInFlight = true
    var state = RecordingBarState(d)
    #expect(state.phase == .checking && state.status == "Checking OBS…" && state.obsSeconds == nil)
    #expect(state.crossRecorderStopWarning == nil)
    d.obs.commandInFlight = false
    state = RecordingBarState(d)
    #expect(state.phase == .unknown && state.status == "OBS status unknown")
    #expect(state.statusHelp?.contains("in OBS") == true && state.statusHelp?.contains("Stop") == true)
    #expect(!state.canRecord && !state.canTime && state.obsSeconds == nil)
    d.obs.recordingUnknown = false
    state = RecordingBarState(d)
    #expect(state.phase == .recording && state.status == "OBS recording" && state.obsSeconds == 42)
}

/// Reports a synthetic body-started recording and can hold a fake Stop in flight.
/// The fixture opens no device, USB lease, or network connection.
@MainActor private final class InterlockedRecordingFixture: TetherCamera, CameraMovie {
    var movie: (any CameraMovie)? { self }
    private(set) var stops = 0
    private var holdStop = true
    private var stopWaiter: CheckedContinuation<Void, Never>?

    func open() async throws {}
    func readings() async throws -> [CameraReadout] { [] }
    func available() async throws -> Bool { true }
    func elapsed() async throws -> Int { 9 }
    func start() async throws -> Int { 9 }
    func stop() async throws {
        stops += 1
        if holdStop { await withCheckedContinuation { stopWaiter = $0 } }
    }
    func close() async throws {}
    func releaseStop() {
        holdStop = false
        stopWaiter?.resume()
        stopWaiter = nil
    }
}

@Test @MainActor func recordingBarExplainsOBSInterlockForConfirmedCameraAndPhone() async throws {
    for isPhone in [false, true] {
        let d = makeRecordingDirector()
        let fixture = InterlockedRecordingFixture()
        defer { fixture.releaseStop(); d.camera.shutdown() }
        let model = TetherModel(name: "Fixture", setup: "", make: { fixture })
        let source = CameraSource(id: isPhone ? CameraSource.blackmagic.id : "fixture.interlocked-camera",
                                  name: "Fixture", model: model, supportsDemo: true)
        await d.camera.select(source, connect: false)
        d.camera.tether.connect(model, demo: false, preview: false)
        for _ in 0..<200 where !d.camera.isReady || !d.camera.canRecord || !d.camera.recording {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(d.camera.isReady && d.camera.canRecord && d.camera.recording)
        let began = try #require(d.camera.recordingSince)
        #expect(RecordingBarState(d).canRecord)
        d.obs.state = .ready
        d.obs.recording = true
        d.obs.seconds = 42
        d.obs.commandInFlight = true
        var state = RecordingBarState(d)
        #expect(!state.canRecord && state.cameraStart == began && state.obsSeconds == nil)
        #expect(state.status == (isPhone ? "Phone recording · OBS checking" : "Camera recording · OBS checking"))
        let warning = try #require(state.crossRecorderStopWarning)
        #expect(warning.contains("App Stop is unavailable"))
        #expect(warning.contains(isPhone ? "phone's camera app" : "camera body"))
        #expect(state.statusHelp == warning)

        // An unknown OBS result does not erase a separately confirmed camera clock.
        d.obs.recordingUnknown = true
        state = RecordingBarState(d)
        #expect(state.unknown && state.cameraStart == began && state.obsSeconds == nil && !state.canRecord)
        state.perform(on: d, timed: false)
        d.toggleRecord()
        #expect(fixture.stops == 0 && d.camera.recording)

        // A Director recorder command remains conservative and is not named OBS
        // merely because OBS is also waiting for an unrelated command.
        d.recorderBusy = true
        state = RecordingBarState(d)
        #expect(state.cameraStart == nil && state.status == "Stopping recorder…")
        d.recorderBusy = false

        // A camera transition also hides its clock even while OBS is pending.
        let stop = Task { try await d.camera.stopRecording() }
        for _ in 0..<200 where fixture.stops == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try #require(fixture.stops == 1 && d.camera.busy)
        state = RecordingBarState(d)
        #expect(state.cameraStart == nil && state.status == (isPhone ? "Stopping phone…" : "Stopping camera…"))
        #expect(state.crossRecorderStopWarning != nil && !state.canRecord)
        fixture.releaseStop()
        try await stop.value
        await d.camera.finish()
    }
}

@Test @MainActor func recordingBarExplainsOBSInterlockDuringDemo() async throws {
    let d = makeRecordingDirector()
    d.camera.startDemo()
    try await d.camera.startRecording()
    d.obs.commandInFlight = true
    let state = RecordingBarState(d)
    #expect(!state.canRecord && state.cameraStart != nil)
    #expect(state.status == "Demo running · OBS checking")
    #expect(state.crossRecorderStopWarning?.contains("The demo saves no video") == true)
    #expect(state.crossRecorderStopWarning?.contains("camera body") == false)
    d.obs.commandInFlight = false
    try await d.camera.stopRecording()
    await d.camera.finish()
}

@MainActor private final class LostRecordingStatus: TetherCamera, CameraMovieObserver {
    var observation: (any CameraMovieObserver)? { self }
    func open() async throws {}
    func readings() async throws -> [CameraReadout] { [] }
    func close() async throws {}
    func elapsed() async throws -> Int { throw CameraError("Synthetic status loss") }
}

@Test @MainActor func recordingBarNamesUnknownCameraAndPhoneAndWhereToStop() async throws {
    for isPhone in [false, true] {
        let d = makeRecordingDirector()
        let fixture = LostRecordingStatus()
        let model = TetherModel(name: "Fixture", setup: "", make: { fixture })
        let source = CameraSource(id: isPhone ? CameraSource.blackmagic.id : "fixture.camera",
                                  name: "Fixture", model: model, supportsDemo: true)
        await d.camera.select(source, connect: false)
        // The fixture has no USB lease, socket, discovery, or real device.
        d.camera.tether.connect(model, demo: false, preview: false)
        for _ in 0..<100 where !d.camera.recordingUnknown || d.camera.tether.phase != .idle {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(d.camera.recordingUnknown && d.camera.tether.phase == .idle)
        var state = RecordingBarState(d)
        #expect(state.phase == .unknown && state.status == (isPhone ? "Phone status unknown" : "Camera status unknown"))
        #expect(state.statusHelp?.contains(isPhone ? "on the phone" : "on the camera") == true)
        #expect(state.statusHelp?.contains("Stop") == true && !state.canRecord && !state.canTime)
        d.obs.recordingUnknown = true
        state = RecordingBarState(d)
        #expect(state.status == (isPhone ? "Phone and OBS unknown" : "Camera and OBS unknown"))
        #expect(state.statusHelp?.contains("OBS") == true)
        d.obs.commandInFlight = true
        state = RecordingBarState(d)
        #expect(state.phase == .unknown && state.cameraStart == nil && !state.canRecord)
        #expect(state.status == (isPhone ? "Phone unknown · OBS checking" : "Camera unknown · OBS checking"))
        #expect(state.crossRecorderStopWarning?.contains(isPhone ? "phone's camera app" : "camera body") == true)
        #expect(state.statusHelp == state.crossRecorderStopWarning)
        await d.camera.finish()
    }
}

@Test @MainActor func staleTimedActionCannotStartADifferentOrEditedShot() async throws {
    let d = makeRecordingDirector()
    d.camera.startDemo()
    let data = Data(#"{"title":"First","line":"","framing":"","light":"","seconds":8}"#.utf8)
    let first = try JSONDecoder().decode(Shot.self, from: data)
    let second = try JSONDecoder().decode(Shot.self, from: data)
    d.script = Script(title: "Test", look: "", shots: [first, second])
    let previousShot = RecordingBarState(d)
    d.shotIndex = 1
    #expect(previousShot.canTime && RecordingBarState(d).canTime)
    previousShot.perform(on: d, timed: true)
    #expect(d.task == nil)

    let previousDuration = RecordingBarState(d)
    d.script?.shots[1].seconds = 12
    #expect(RecordingBarState(d).timingSummary == "5s countdown · 14s take total")
    previousDuration.perform(on: d, timed: true)
    #expect(d.task == nil)
    let previousRevision = RecordingBarState(d)
    d.shotIndex = 0
    d.shotIndex = 1
    previousRevision.perform(on: d, timed: true)
    #expect(d.task == nil)
    await d.camera.finish()
}

@Test @MainActor func staleManualStartIsRejectedButStopIgnoresShotChanges() async throws {
    let d = makeRecordingDirector()
    d.camera.startDemo()
    let data = Data(#"{"title":"First","line":"","framing":"","light":"","seconds":8}"#.utf8)
    let first = try JSONDecoder().decode(Shot.self, from: data)
    let second = try JSONDecoder().decode(Shot.self, from: data)
    d.script = Script(title: "Test", look: "", shots: [first, second])
    let previousShot = RecordingBarState(d)
    d.shotIndex = 1
    previousShot.perform(on: d, timed: false)
    #expect(d.task == nil && !d.camera.recording)

    // Changing away and back restores the same shot value, but not its revision.
    let previousRevision = RecordingBarState(d)
    let revision = d.scriptRevision
    d.shotIndex = 0
    d.shotIndex = 1
    #expect(d.shot == second && d.scriptRevision != revision)
    previousRevision.perform(on: d, timed: false)
    #expect(d.task == nil && !d.camera.recording)

    RecordingBarState(d).perform(on: d, timed: false)
    await d.task?.value
    try #require(d.camera.recording)
    let stop = RecordingBarState(d)
    d.script?.shots[1].title = "Edited while recording"
    stop.perform(on: d, timed: false)
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while d.camera.recording && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(!d.camera.recording)
    await d.camera.finish()
}

@Test func separateOBSStopSnapshotRejectsChangedRecorderOrCameraTake() throws {
    let camera = UUID(), recorder = UUID(), began = Date(), cameraSince = Date(timeIntervalSince1970: 100)
    let route = RecordingRoute(destination: .obs, camera: camera, recorder: recorder, format: "Rant", since: began)
    let snapshot = try #require(RecordingBarState.SeparateOBSStop(route: route, cameraSince: cameraSince))
    #expect(snapshot.matches(RecordingBarState.SeparateOBSStop(route: route, cameraSince: cameraSince)))
    #expect(!snapshot.matches(nil))
    #expect(RecordingBarState.SeparateOBSStop(route: nil, cameraSince: cameraSince) == nil)
    #expect(RecordingBarState.SeparateOBSStop(route: route, cameraSince: nil) == nil)

    let replacements = [
        RecordingRoute(destination: .obs, camera: UUID(), recorder: recorder, format: "Rant", since: began),
        RecordingRoute(destination: .obs, camera: camera, recorder: UUID(), format: "Rant", since: began),
        RecordingRoute(destination: .obs, camera: camera, recorder: recorder, format: "Vertical", since: began),
        RecordingRoute(destination: .obs, camera: camera, recorder: recorder, format: "Rant", since: began.addingTimeInterval(1))
    ]
    for replacement in replacements {
        #expect(!snapshot.matches(RecordingBarState.SeparateOBSStop(route: replacement, cameraSince: cameraSince)))
    }
    #expect(!snapshot.matches(RecordingBarState.SeparateOBSStop(route: route, cameraSince: cameraSince.addingTimeInterval(1))))
}

@MainActor private final class RetainedUnknownTally: TetherCamera, CameraMovieObserver {
    var observation: (any CameraMovieObserver)? { self }
    var loseTally = false
    private(set) var closing = false
    private var released = false
    private var closeWaiter: CheckedContinuation<Void, Never>?

    func open() async throws {}
    func readings() async throws -> [CameraReadout] { [] }
    func elapsed() async throws -> Int {
        if loseTally { throw CameraError("Synthetic tally loss") }
        return 9
    }
    func close() async throws {
        closing = true
        if !released { await withCheckedContinuation { closeWaiter = $0 } }
    }
    func releaseClose() {
        released = true
        closeWaiter?.resume()
        closeWaiter = nil
    }
}

@Test @MainActor func separateOBSStopRechecksBeforeAndAfterScheduling() async throws {
    var commands: [String] = []
    let obs = OBS { method, _ in
        commands.append(method)
        throw CameraError("Unexpected synthetic OBS command")
    }
    let frames = FrameStore()
    let camera = Camera(frames: frames, simulatedOnly: true)
    let d = Director(camera: camera, frames: frames, obs: obs)
    let fixture = RetainedUnknownTally()
    defer { fixture.releaseClose(); camera.shutdown() }
    let model = TetherModel(name: "Fixture", setup: "", make: { fixture })
    let source = CameraSource(id: "fixture.retained-tally", name: "Fixture", model: model, supportsDemo: true)
    await camera.select(source, connect: false)
    camera.tether.connect(model, demo: false, preview: false)
    for _ in 0..<200 where !camera.isReady { try await Task.sleep(for: .milliseconds(10)) }
    try #require(camera.isReady && camera.recording && !camera.recordingUnknown)
    obs.state = .ready
    obs.recording = true
    fixture.loseTally = true
    for _ in 0..<200 where !fixture.closing { try await Task.sleep(for: .milliseconds(10)) }
    try #require(fixture.closing && camera.recording && camera.recordingUnknown)

    let old = RecordingBarState(d)
    #expect(old.separateOBSStop != nil && old.stopping && !old.canRecord)
    obs.format = .vertical
    #expect(old.stopOBSSeparately(on: d) == nil)

    let current = RecordingBarState(d)
    let queued = try #require(current.stopOBSSeparately(on: d))
    let obsSince = try #require(obs.recordingSince)
    obs.recordingSince = obsSince.addingTimeInterval(1)
    await queued.value
    #expect(commands.isEmpty && obs.recording && camera.recording)
    fixture.releaseClose()
    await camera.finish()
}

@Test @MainActor func countdownCancelFollowsItsOwnJobAndNeverStopsAConfirmedTake() async throws {
    let d = makeRecordingDirector()
    d.camera.startDemo()
    let first = Task<Void, Never> { do { try await Task.sleep(for: .seconds(60)) } catch {} }
    d.task = first
    d.busy = "Setting up the shot"
    d.countdown = 5
    let old = RecordingBarState(d)
    let second = Task<Void, Never> { do { try await Task.sleep(for: .seconds(60)) } catch {} }
    d.task = second
    old.cancelCountdown(on: d)
    #expect(!first.isCancelled && !second.isCancelled && d.countdown == 5)

    let current = RecordingBarState(d)
    d.countdown = nil
    try await d.camera.startRecording()
    current.cancelCountdown(on: d)
    #expect(!second.isCancelled && d.camera.recording)
    first.cancel(); second.cancel()
    await first.value; await second.value
    d.busy = nil
    try await d.camera.stopRecording()
    await d.camera.finish()
}

@Test @MainActor func countdownCancelLeavesAnExistingOBSRecordingRunning() async {
    let d = makeRecordingDirector()
    d.obs.state = .ready
    d.obs.recording = true
    let job = Task<Void, Never> { do { try await Task.sleep(for: .seconds(60)) } catch {} }
    d.task = job
    d.busy = "Setting up the shot"
    d.countdown = 5
    let state = RecordingBarState(d)
    #expect(state.canCancelCountdown && state.countdownEffect == "OBS keeps recording")
    d.countdown = 4 // The same job remains cancellable as the countdown advances.
    state.cancelCountdown(on: d)
    #expect(job.isCancelled && d.countdown == nil && d.obs.recording && !d.obs.commandInFlight)
    await job.value
}

@Test @MainActor func countdownCancelRejectsAReplacedRecorderSession() async {
    let d = makeRecordingDirector()
    d.camera.startDemo()
    let job = Task<Void, Never> { do { try await Task.sleep(for: .seconds(60)) } catch {} }
    d.task = job
    d.busy = "Setting up the shot"
    d.countdown = 3
    let old = RecordingBarState(d)
    d.camera.startDemo()
    old.cancelCountdown(on: d)
    #expect(!job.isCancelled && d.countdown == 3)
    RecordingBarState(d).cancelCountdown(on: d)
    #expect(job.isCancelled && d.countdown == nil && !d.camera.recording)
    await job.value
    await d.camera.finish()
}

@Test @MainActor func recordingActionsRejectStaleSessionsAndBusyCommands() async {
    let d = makeRecordingDirector()
    d.camera.startDemo()
    let previous = RecordingBarState(d)
    d.camera.startDemo()
    previous.perform(on: d, timed: false)
    previous.perform(on: d, timed: true)
    #expect(d.task == nil)
    let current = RecordingBarState(d)
    d.recorderBusy = true
    current.perform(on: d, timed: false)
    current.perform(on: d, timed: true)
    #expect(d.task == nil)
    await d.camera.finish()
}

@Test @MainActor func manualDemoStopNeverReportsASavedClip() async throws {
    let d = makeRecordingDirector()
    d.camera.startDemo()
    RecordingBarState(d).perform(on: d, timed: false)
    await d.task?.value
    try #require(d.camera.recording)
    RecordingBarState(d).perform(on: d, timed: false)
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while d.notes.isEmpty && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(!d.camera.recording)
    #expect(d.notes.last?.text == "Demo ended. No video was saved.")
    await d.camera.finish()
}
