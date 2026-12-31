import Foundation
import StudioCore
import Testing
@testable import FX3Director

/// A suspended operation deliberately ignores task cancellation until released.
@MainActor private final class StopFixtureGate {
    private(set) var waiting = false
    private(set) var released = false
    private var waiter: CheckedContinuation<Void, Never>?

    func wait() async {
        waiting = true
        guard !released else { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func release() {
        guard !released else { return }
        released = true
        waiter?.resume()
        waiter = nil
    }
}

/// In-memory camera only: no USB lease, discovery, sockets, or real recording.
@MainActor private final class StopFixtureCamera: TetherCamera, CameraMovie {
    var movie: (any CameraMovie)? { self }
    var rolling: Bool
    var holdStart = false, holdStop = false
    private(set) var starts = 0, stops = 0
    let startGate = StopFixtureGate(), stopGate = StopFixtureGate()

    init(rolling: Bool) { self.rolling = rolling }
    func open() async throws {}
    func readings() async throws -> [CameraReadout] { [] }
    func available() async throws -> Bool { true }
    func elapsed() async throws -> Int { rolling ? 1 : 0 }
    func start() async throws -> Int {
        starts += 1
        if holdStart { await startGate.wait() }
        rolling = true
        return 1
    }
    func stop() async throws {
        stops += 1
        if holdStop { await stopGate.wait() }
        rolling = false
    }
    func close() async throws {}
}

/// Only a fake request closure is supplied to OBS; it never opens a socket.
@MainActor private final class StopFixtureOBS {
    var rolling = true
    var holdStop = false
    private(set) var commands: [String] = []
    let stopGate = StopFixtureGate()

    func request(_ name: String, _ data: [String: Any]) async throws -> [String: Any] {
        commands.append(name)
        switch name {
        case "GetRecordStatus": return ["outputActive": rolling, "outputDuration": 5_000]
        case "GetStreamStatus": return ["outputActive": false, "outputDuration": 0]
        case "StopRecord":
            if holdStop { await stopGate.wait() }
            rolling = false
            return [:]
        default: throw CameraError("Unexpected synthetic OBS command")
        }
    }
}

/// A stream confirmation can be held after its command is sent. This transport
/// is entirely in memory and fails if cancellation interrupts verification.
@MainActor private final class StopFixtureStream {
    var live = true
    var holdCommand = true
    private(set) var commands: [String] = []
    let commandGate = StopFixtureGate()

    func request(_ name: String, _ data: [String: Any]) async throws -> [String: Any] {
        commands.append(name)
        switch name {
        case "GetRecordStatus": return ["outputActive": false, "outputDuration": 0]
        case "GetStreamStatus": return ["outputActive": live, "outputDuration": 5_000]
        case "StopStream":
            if holdCommand { await commandGate.wait() }
            try Task.checkCancellation()
            live = false
            return [:]
        default: throw CameraError("Unexpected synthetic OBS stream command")
        }
    }
}

@MainActor private func waitForStopFixture(_ condition: @MainActor () -> Bool) async throws {
    for _ in 0..<300 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw CameraError("The synthetic recorder fixture did not reach the expected state.")
}

@MainActor private final class StopFixture {
    let suite: String
    let defaults: UserDefaults
    let recorder: StopFixtureCamera
    let camera: Camera
    let director: Director

    init(rolling: Bool = false, obs: OBS? = nil) throws {
        let suite = "UnblockedRecordingStopTests.\(UUID())"
        guard let defaults = UserDefaults(suiteName: suite) else { throw CameraError("Could not create fixture preferences.") }
        let frames = FrameStore()
        let camera = Camera(frames: frames, simulatedOnly: true)
        self.suite = suite
        self.defaults = defaults
        self.recorder = StopFixtureCamera(rolling: rolling)
        self.camera = camera
        self.director = Director(camera: camera, frames: frames, obs: obs, defaults: defaults,
                                 directory: TestScratch.parent.appendingPathComponent(UUID().uuidString))
        director.speak = false
    }

    func connect(isPhone: Bool = false) async throws {
        let fake = recorder
        let model = TetherModel(name: "Synthetic recorder", setup: "", make: { fake })
        let source = CameraSource(id: isPhone ? CameraSource.blackmagic.id : "fixture.unblocked-stop",
                                  name: model.name, model: model, supportsDemo: true)
        await camera.select(source, connect: false)
        camera.wantsLiveView = false
        camera.tether.connect(model, demo: false, preview: false)
        try await waitForStopFixture { self.camera.isReady && self.camera.canRecord }
    }

    func clean() {
        recorder.startGate.release()
        recorder.stopGate.release()
        director.stopEverything()
        camera.shutdown()
        defaults.removePersistentDomain(forName: suite)
    }

    func finish() async throws {
        recorder.startGate.release()
        recorder.stopGate.release()
        camera.shutdown()
        try await waitForStopFixture { self.camera.tether.phase == .idle }
    }
}

@MainActor private func stoppedCardPlan(_ fixture: StopFixture, owner: TakeRecord.Owner) -> TakeCoordinator {
    let id = fixture.camera.sessionID
    let route = RecordingRoute(destination: .card, camera: id, recorder: id, format: "", since: nil)
    return TakeCoordinator(route: route, owner: owner, shotID: nil, title: "Synthetic take")
}

@MainActor private func ongoingOBSSection(_ fixture: StopFixture, parent: UUID? = nil) throws -> TakeCoordinator {
    let obs = fixture.director.obs
    guard let since = obs.recordingSince else { throw CameraError("Missing synthetic OBS start.") }
    let route = RecordingRoute(destination: .obs, camera: fixture.camera.sessionID,
                               recorder: obs.sessionID, format: obs.format.rawValue, since: since)
    var take = TakeCoordinator(route: route, owner: .timed, shotID: nil,
                               title: "Synthetic section", parentTakeID: parent)
    guard try !take.arm(current: route, cancelled: false) else { throw CameraError("Unexpected synthetic OBS start.") }
    try take.confirm(route, at: since, offset: 0)
    return take
}

@Test @MainActor func explicitCameraStopDoesNotWaitForUnrelatedCancelledJob() async throws {
    let fixture = try StopFixture(rolling: true)
    let job = StopFixtureGate()
    defer { job.release(); fixture.clean() }
    try await fixture.connect()
    fixture.recorder.holdStop = true
    fixture.director.start("Unrelated fixture work") { await job.wait() }
    try await waitForStopFixture { job.waiting }
    #expect(RecordingBarState(fixture.director).canRecord)
    #expect(!fixture.director.taskMayOwnRecorder)

    // Both presses can be queued before the first Stop task starts.
    fixture.director.toggleRecord()
    fixture.director.toggleRecord()
    try await waitForStopFixture { fixture.recorder.stopGate.waiting }
    #expect(fixture.recorder.stops == 1 && fixture.director.recorderBusy)
    #expect(fixture.camera.recording && !job.released && fixture.director.task?.isCancelled == true)
    fixture.director.toggleRecord()
    #expect(fixture.recorder.stops == 1)

    fixture.recorder.stopGate.release()
    try await waitForStopFixture { !fixture.camera.recording && !fixture.director.recorderBusy }
    #expect(fixture.director.busy == "Unrelated fixture work" && !job.released)
    job.release()
    try await waitForStopFixture { fixture.director.busy == nil }
    #expect(fixture.recorder.stops == 1 && !fixture.director.taskMayOwnRecorder)
    try await fixture.finish()
}

@MainActor private func stopDuringStreamConfirmation(isPhone: Bool) async throws {
    let transport = StopFixtureStream()
    let obs = OBS { name, data in try await transport.request(name, data) }
    let fixture = try StopFixture(rolling: true, obs: obs)
    defer { transport.commandGate.release(); fixture.clean() }
    try await fixture.connect(isPhone: isPhone)
    fixture.recorder.holdStop = true
    obs.state = .ready
    obs.streaming = true
    let choice = try #require(obs.streamConfirmation)
    fixture.director.start("Synthetic stream confirmation", kind: .obsStream) {
        try await obs.confirmStream(choice)
    }
    let streamJob = try #require(fixture.director.task)
    try await waitForStopFixture { transport.commandGate.waiting }
    #expect(obs.commandInFlight && obs.commandKind == .stream && obs.recordingUnknown)
    fixture.director.taskMayOwnRecorder = true // An ambiguous owner must fail closed.
    #expect(!RecordingBarState(fixture.director).canRecord)
    fixture.director.taskMayOwnRecorder = false
    let state = RecordingBarState(fixture.director)
    #expect(state.canRecord && state.cameraStart != nil && state.crossRecorderStopWarning == nil)
    state.perform(on: fixture.director, timed: false)
    state.perform(on: fixture.director, timed: false)
    try await waitForStopFixture { fixture.recorder.stopGate.waiting }
    #expect(fixture.recorder.stops == 1 && !streamJob.isCancelled)
    #expect(obs.commandInFlight && transport.live && !transport.commands.contains("StopRecord"))
    #expect(!RecordingBarState(fixture.director).canRecord)

    fixture.recorder.stopGate.release()
    try await waitForStopFixture { !fixture.camera.recording && !fixture.director.recorderBusy }
    #expect(!streamJob.isCancelled && obs.commandInFlight && transport.live)
    transport.commandGate.release()
    try await waitForStopFixture { fixture.director.busy == nil }
    #expect(!obs.streaming && !obs.recordingUnknown && !obs.commandInFlight && obs.commandKind == nil)
    #expect(transport.commands.filter { $0 == "StopStream" }.count == 1 && fixture.recorder.stops == 1)
    try await fixture.finish()
}

@Test @MainActor func cameraStopDoesNotCancelAnInFlightStreamConfirmation() async throws {
    try await stopDuringStreamConfirmation(isPhone: false)
}

@Test @MainActor func phoneStopDoesNotCancelAnInFlightStreamConfirmation() async throws {
    try await stopDuringStreamConfirmation(isPhone: true)
}

@Test @MainActor func cameraStopKeepsAStreamJobThatHasNotSentItsCommand() async throws {
    let transport = StopFixtureStream()
    transport.holdCommand = false
    let obs = OBS { name, data in try await transport.request(name, data) }
    let fixture = try StopFixture(rolling: true, obs: obs)
    let beforeCommand = StopFixtureGate()
    defer { beforeCommand.release(); transport.commandGate.release(); fixture.clean() }
    try await fixture.connect()
    obs.state = .ready
    obs.streaming = true
    let choice = try #require(obs.streamConfirmation)
    fixture.director.start("Synthetic stream preparation", kind: .obsStream) {
        await beforeCommand.wait()
        try await obs.confirmStream(choice)
    }
    let streamJob = try #require(fixture.director.task)
    try await waitForStopFixture { beforeCommand.waiting }
    #expect(!obs.commandInFlight && RecordingBarState(fixture.director).canRecord)
    fixture.director.toggleRecord()
    try await waitForStopFixture { fixture.recorder.stops == 1 && !fixture.camera.recording }
    #expect(!streamJob.isCancelled && transport.commands.isEmpty)
    beforeCommand.release()
    try await waitForStopFixture { fixture.director.busy == nil }
    #expect(!obs.streaming && transport.commands.filter { $0 == "StopStream" }.count == 1)
    try await fixture.finish()
}

@Test @MainActor func cameraStopStillBlocksForARecordingCommandEvenWithAStreamJob() async throws {
    let transport = StopFixtureOBS()
    transport.holdStop = true
    let obs = OBS { name, data in try await transport.request(name, data) }
    let fixture = try StopFixture(rolling: true, obs: obs)
    let streamJobGate = StopFixtureGate()
    defer { streamJobGate.release(); transport.stopGate.release(); fixture.clean() }
    try await fixture.connect()
    obs.state = .ready
    obs.recording = true
    fixture.director.start("Synthetic stream preparation", kind: .obsStream) { await streamJobGate.wait() }
    try await waitForStopFixture { streamJobGate.waiting }
    var obsFinished = false
    var obsFailed = false
    Task {
        do { _ = try await obs.stopRecording() } catch { obsFailed = true }
        obsFinished = true
    }
    try await waitForStopFixture { transport.stopGate.waiting }
    #expect(obs.commandInFlight && obs.commandKind == .recording && fixture.director.hasIndependentStreamJob)
    let state = RecordingBarState(fixture.director)
    #expect(!state.canRecord && state.crossRecorderStopWarning != nil)
    state.perform(on: fixture.director, timed: false)
    fixture.director.toggleRecord()
    #expect(fixture.recorder.stops == 0 && fixture.director.task?.isCancelled == false)
    transport.stopGate.release()
    try await waitForStopFixture { obsFinished }
    #expect(!obsFailed && !obs.commandInFlight && obs.commandKind == nil)
    fixture.director.toggleRecord()
    try await waitForStopFixture { fixture.recorder.stops == 1 && !fixture.camera.recording }
    #expect(fixture.director.task?.isCancelled == false)
    streamJobGate.release()
    try await waitForStopFixture { fixture.director.busy == nil }
    try await fixture.finish()
}

@Test @MainActor func cameraStopStillBlocksForAnUnownedStreamCommand() async throws {
    let transport = StopFixtureStream()
    let obs = OBS { name, data in try await transport.request(name, data) }
    let fixture = try StopFixture(rolling: true, obs: obs)
    defer { transport.commandGate.release(); fixture.clean() }
    try await fixture.connect()
    obs.state = .ready
    obs.streaming = true
    let choice = try #require(obs.streamConfirmation)
    // Untyped callers are not assumed to be independent, even if OBS reports
    // that the command is a stream operation.
    fixture.director.start("Untyped synthetic job") { try await obs.confirmStream(choice) }
    try await waitForStopFixture { transport.commandGate.waiting }
    #expect(obs.commandKind == .stream && !fixture.director.hasIndependentStreamJob)
    #expect(!RecordingBarState(fixture.director).canRecord)
    fixture.director.toggleRecord()
    #expect(fixture.recorder.stops == 0 && fixture.director.task?.isCancelled == false)
    transport.commandGate.release()
    try await waitForStopFixture { fixture.director.busy == nil }
    fixture.director.toggleRecord()
    try await waitForStopFixture { fixture.recorder.stops == 1 && !fixture.camera.recording }
    try await fixture.finish()
}

@Test @MainActor func cameraStopRechecksItsRouteWhileStreamConfirmationIsPending() async throws {
    let transport = StopFixtureStream()
    let obs = OBS { name, data in try await transport.request(name, data) }
    let fixture = try StopFixture(rolling: true, obs: obs)
    defer { transport.commandGate.release(); fixture.clean() }
    try await fixture.connect()
    obs.state = .ready
    obs.streaming = true
    let choice = try #require(obs.streamConfirmation)
    fixture.director.start("Synthetic stream confirmation", kind: .obsStream) {
        try await obs.confirmStream(choice)
    }
    try await waitForStopFixture { transport.commandGate.waiting }
    #expect(RecordingBarState(fixture.director).canRecord)
    fixture.director.toggleRecord()
    fixture.camera.shutdown() // The queued Stop must not use a disconnected recorder.
    try await Task.sleep(for: .milliseconds(100))
    #expect(fixture.recorder.stops == 0 && fixture.director.task?.isCancelled == false)
    transport.commandGate.release()
    try await waitForStopFixture { fixture.director.busy == nil }
    #expect(!obs.streaming && fixture.recorder.stops == 0)
    try await fixture.finish()
}

@Test @MainActor func explicitStopWaitsForArmedTakeOwnershipHandoff() async throws {
    let fixture = try StopFixture()
    let handoff = StopFixtureGate()
    defer { handoff.release(); fixture.clean() }
    try await fixture.connect()
    fixture.recorder.holdStop = true
    let plan = stoppedCardPlan(fixture, owner: .timed)
    fixture.director.captureAttemptOrigin(plan.record)
    fixture.director.start("Synthetic start handoff") {
        fixture.director.taskMayOwnRecorder = true
        let take = try await fixture.director.arm(plan)
        // Model a canceled task parked after arm returned but before it has
        // published the running coordinator for its cleanup path.
        await handoff.wait()
        fixture.director.runningTake = take
    }
    try await waitForStopFixture { handoff.waiting }
    #expect(fixture.camera.recording && !fixture.director.recorderBusy)
    #expect(fixture.director.runningTake == nil && fixture.director.taskMayOwnRecorder)
    fixture.director.toggleRecord()
    fixture.director.toggleRecord()
    try await Task.sleep(for: .milliseconds(120))
    #expect(fixture.recorder.stops == 0 && !fixture.director.recorderBusy)

    handoff.release()
    try await waitForStopFixture { fixture.recorder.stopGate.waiting }
    #expect(fixture.recorder.stops == 1 && fixture.director.runningTake == nil)
    fixture.director.toggleRecord()
    fixture.recorder.stopGate.release()
    try await waitForStopFixture { !fixture.camera.recording && !fixture.director.recorderBusy }
    try await waitForStopFixture { fixture.director.busy == nil }
    try await Task.sleep(for: .milliseconds(30))
    #expect(fixture.recorder.stops == 1 && !fixture.director.taskMayOwnRecorder)
    #expect(fixture.director.historyStore.attempts.first { $0.id == plan.record.id }?.outcome == .cancelled)
    try await fixture.finish()
}

@Test @MainActor func actualManualStartKeepsOwnershipThroughRecorderCommand() async throws {
    let fixture = try StopFixture()
    defer { fixture.clean() }
    try await fixture.connect()
    fixture.recorder.holdStart = true
    fixture.recorder.holdStop = true
    fixture.director.toggleRecord()
    try await waitForStopFixture { fixture.recorder.startGate.waiting }
    #expect(fixture.director.taskMayOwnRecorder && fixture.director.recorderBusy && fixture.camera.busy)
    fixture.director.toggleRecord()
    #expect(fixture.recorder.stops == 0)
    fixture.recorder.startGate.release()
    try await waitForStopFixture {
        fixture.camera.recording && fixture.director.manualTake != nil && fixture.director.busy == nil
    }
    #expect(!fixture.director.taskMayOwnRecorder && fixture.recorder.starts == 1)
    fixture.director.toggleRecord()
    fixture.director.toggleRecord()
    try await waitForStopFixture { fixture.recorder.stopGate.waiting }
    #expect(fixture.recorder.stops == 1)
    fixture.recorder.stopGate.release()
    try await waitForStopFixture { !fixture.camera.recording && !fixture.director.recorderBusy }
    #expect(fixture.recorder.stops == 1 && fixture.director.manualTake == nil)
    try await fixture.finish()
}

@Test @MainActor func canceledPreparationCannotStartAfterBodyRecordingIsStopped() async throws {
    let fixture = try StopFixture()
    let setup = StopFixtureGate()
    defer { setup.release(); fixture.clean() }
    try await fixture.connect()
    let plan = stoppedCardPlan(fixture, owner: .timed)
    fixture.director.captureAttemptOrigin(plan.record)
    var resumed = false
    fixture.director.start("Preparing synthetic take") {
        await setup.wait()
        resumed = true
        fixture.director.taskMayOwnRecorder = true
        _ = try await fixture.director.arm(plan)
    }
    try await waitForStopFixture { setup.waiting }
    fixture.recorder.rolling = true // Simulates a start on the camera body.
    try await waitForStopFixture { fixture.camera.recording }
    fixture.director.toggleRecord()
    try await waitForStopFixture { fixture.recorder.stops == 1 && !fixture.camera.recording }
    #expect(!setup.released && fixture.recorder.starts == 0)
    setup.release()
    try await waitForStopFixture { fixture.director.busy == nil }
    #expect(resumed && fixture.recorder.starts == 0 && fixture.recorder.stops == 1)
    #expect(!fixture.director.taskMayOwnRecorder)
    try await fixture.finish()
}

@Test @MainActor func cameraStopDoesNotTreatAnOBSSectionAsItsOwnedCardTake() async throws {
    let transport = StopFixtureOBS()
    let obs = OBS { name, data in try await transport.request(name, data) }
    let fixture = try StopFixture(obs: obs)
    let sectionJob = StopFixtureGate()
    defer { sectionJob.release(); transport.stopGate.release(); fixture.clean() }
    try await fixture.connect()
    obs.state = .ready
    obs.recording = true
    let section = try ongoingOBSSection(fixture)
    fixture.director.captureAttemptOrigin(section.record)
    fixture.director.start("Synthetic OBS section") {
        fixture.director.taskMayOwnRecorder = true
        fixture.director.runningTake = section
        fixture.director.recordAttempt(section.record)
        await sectionJob.wait()
    }
    try await waitForStopFixture { sectionJob.waiting }
    fixture.recorder.rolling = true // A different recorder starts externally.
    try await waitForStopFixture { fixture.camera.recording }
    fixture.director.toggleRecord()
    try await Task.sleep(for: .milliseconds(100))
    #expect(fixture.recorder.stops == 0 && transport.commands.isEmpty)
    sectionJob.release()
    try await waitForStopFixture { fixture.recorder.stops == 1 && !fixture.camera.recording }
    #expect(obs.recording && transport.commands.isEmpty)
    #expect(fixture.director.historyStore.attempts.first { $0.id == section.record.id }?.outcome == .cancelled)
    try await waitForStopFixture { fixture.director.busy == nil }
    try await fixture.finish()
}

@Test @MainActor func explicitOBSStopFinishesSectionThenStopsManualFileOnce() async throws {
    let transport = StopFixtureOBS()
    transport.holdStop = true
    let obs = OBS { name, data in try await transport.request(name, data) }
    let fixture = try StopFixture(obs: obs)
    let sectionJob = StopFixtureGate()
    defer { sectionJob.release(); transport.stopGate.release(); fixture.clean() }
    try await fixture.connect()
    obs.state = .ready
    obs.recording = true
    let since = try #require(obs.recordingSince)
    let current = RecordingRoute(destination: .obs, camera: fixture.camera.sessionID,
                                 recorder: obs.sessionID, format: obs.format.rawValue, since: since)
    let idle = RecordingRoute(destination: .obs, camera: current.camera, recorder: current.recorder,
                              format: current.format, since: nil)
    var parent = TakeCoordinator(route: idle, owner: .manual, shotID: nil, title: "Synthetic OBS file")
    _ = try parent.arm(current: idle, cancelled: false)
    try parent.confirm(current, at: since, offset: 0)
    let manual = parent
    let section = try ongoingOBSSection(fixture, parent: manual.record.id)
    fixture.director.captureAttemptOrigin(manual.record)
    fixture.director.captureAttemptOrigin(section.record)
    fixture.director.manualTake = manual
    fixture.director.recordAttempt(manual.record)
    fixture.director.start("Synthetic OBS section") {
        fixture.director.taskMayOwnRecorder = true
        fixture.director.runningTake = section
        fixture.director.recordAttempt(section.record)
        await sectionJob.wait()
    }
    try await waitForStopFixture { sectionJob.waiting }
    fixture.director.toggleRecord()
    fixture.director.toggleRecord()
    #expect(transport.commands.isEmpty)
    sectionJob.release()
    try await waitForStopFixture { transport.stopGate.waiting }
    #expect(transport.commands.filter { $0 == "StopRecord" }.count == 1)
    fixture.director.toggleRecord()
    transport.stopGate.release()
    try await waitForStopFixture { !obs.recording && !fixture.director.recorderBusy }
    try await Task.sleep(for: .milliseconds(30))
    #expect(transport.commands.filter { $0 == "StopRecord" }.count == 1)
    #expect(fixture.recorder.stops == 0 && fixture.director.manualTake == nil)
    #expect(fixture.director.historyStore.attempts.first { $0.id == section.record.id }?.outcome == .cancelled)
    #expect(fixture.director.historyStore.attempts.first { $0.id == manual.record.id }?.outcome == .stopped)
    try await waitForStopFixture { fixture.director.busy == nil }
    try await fixture.finish()
}
