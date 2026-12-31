import Foundation
import StudioCore
import Testing
@testable import FX3Director

/// Holds a fake camera's close after a lost stop response so its last known
/// recording time and uncertain tally coexist. No USB or network is opened.
@MainActor private final class UncertainCameraFixture: TetherCamera, CameraMovie {
    enum LostReply: Error { case stop }
    var movie: (any CameraMovie)? { self }
    private(set) var rolling = false
    private(set) var starts = 0
    private(set) var stops = 0
    private var holdClose = true
    private var closeWaiter: CheckedContinuation<Void, Never>?

    func open() async throws {}
    func readings() async throws -> [CameraReadout] { [] }
    func available() async throws -> Bool { true }
    func elapsed() async throws -> Int { rolling ? 1 : 0 }
    func start() async throws -> Int { starts += 1; rolling = true; return 1 }
    func stop() async throws { stops += 1; throw LostReply.stop }
    func close() async throws {
        if holdClose { await withCheckedContinuation { closeWaiter = $0 } }
    }
    func releaseClose() {
        holdClose = false
        closeWaiter?.resume()
        closeWaiter = nil
    }
}

@Test @MainActor func independentOBSStopUsesOnlyTheCapturedConfirmedOBSRecording() async throws {
    let suite = "IndependentOBSStopTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    let directory = TestScratch.parent.appendingPathComponent(UUID().uuidString)
    let fakeCamera = UncertainCameraFixture()
    let frames = FrameStore()
    let camera = Camera(frames: frames)
    var commands: [String] = []
    var obsRolling = true
    let obs = OBS { method, _ in
        commands.append(method)
        switch method {
        case "GetRecordStatus": return ["outputActive": obsRolling, "outputDuration": 5_000]
        case "GetStreamStatus": return ["outputActive": true, "outputDuration": 10_000]
        case "StopRecord": obsRolling = false; return [:]
        default: throw CameraError("Unexpected fake OBS command")
        }
    }
    let d = Director(camera: camera, frames: frames, obs: obs, defaults: defaults, directory: directory)
    defer {
        fakeCamera.releaseClose()
        camera.disconnect()
        defaults.removePersistentDomain(forName: suite)
        if d.historyStore.isIdleForTests { try? FileManager.default.removeItem(at: directory) }
    }
    let model = TetherModel(name: "Fake camera", setup: "", make: { fakeCamera })
    let source = CameraSource(id: "independent-stop.fixture", name: model.name, model: model)
    await camera.select(source, connect: false)
    camera.wantsLiveView = false
    camera.tether.connect(model, demo: false, preview: false)
    for _ in 0..<200 where !camera.isReady { try await Task.sleep(for: .milliseconds(10)) }
    try #require(camera.isReady)
    try await camera.startRecording()
    obs.state = .ready
    obs.recording = true
    obs.streaming = true
    #expect(d.separateOBSStopRoute == nil)

    do {
        try await camera.stopRecording()
        Issue.record("The fake camera unexpectedly confirmed its lost stop")
    } catch {}
    for _ in 0..<200 where !(camera.recordingUnknown && camera.recording) {
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(camera.recordingUnknown && camera.recording)
    let cameraSince = try #require(camera.recordingSince)
    let original = try #require(d.separateOBSStopRoute)

    let wrongSession = RecordingRoute(destination: .obs, camera: original.camera, recorder: UUID(),
                                      format: original.format, since: original.since)
    await d.stopOBSSeparately(wrongSession, cameraSince: cameraSince)
    await d.stopOBSSeparately(original, cameraSince: cameraSince.addingTimeInterval(1))
    obs.recordingUnknown = true
    await d.stopOBSSeparately(original, cameraSince: cameraSince)
    obs.recordingUnknown = false
    obs.commandInFlight = true
    await d.stopOBSSeparately(original, cameraSince: cameraSince)
    obs.commandInFlight = false
    #expect(commands.isEmpty && obs.recording && fakeCamera.stops == 1)

    // A restarted OBS file invalidates the old button even on the same session.
    obs.recording = false
    obs.recording = true
    obs.recordingSince = try #require(original.since).addingTimeInterval(5)
    await d.stopOBSSeparately(original, cameraSince: cameraSince)
    #expect(commands.isEmpty && obs.recording)
    let current = try #require(d.separateOBSStopRoute)
    try #require(current != original)

    // Retain and finish a real coordinator's in-memory OBS journal while the
    // independent camera stays unknown. The transport is entirely fake.
    let idle = RecordingRoute(destination: .obs, camera: current.camera, recorder: current.recorder,
                              format: current.format, since: nil)
    var manual = TakeCoordinator(route: idle, owner: .manual, shotID: nil, title: "Fixture")
    _ = try manual.arm(current: idle, cancelled: false)
    try manual.confirm(current, at: try #require(current.since), offset: 0)
    d.manualTake = manual
    d.recordAttempt(manual.record)
    await d.stopOBSSeparately(current, cameraSince: cameraSince)
    #expect(commands == ["GetRecordStatus", "GetStreamStatus", "StopRecord", "GetRecordStatus", "GetStreamStatus"])
    #expect(!obs.recording && obs.streaming && !obs.recordingUnknown)
    #expect(camera.recordingUnknown && camera.recording && fakeCamera.starts == 1 && fakeCamera.stops == 1)
    #expect(d.manualTake == nil && !d.recorderBusy)
    #expect(d.historyStore.attempts.first { $0.id == manual.record.id }?.outcome == .stopped)
    #expect(d.notes.last?.text == "OBS recording stopped. Check recording on the camera.")
    await d.stopOBSSeparately(current, cameraSince: cameraSince)
    #expect(commands.filter { $0 == "StopRecord" }.count == 1 && fakeCamera.stops == 1)
    fakeCamera.releaseClose()
    await camera.finish()
    await d.historyStore.waitForWrites()
}
