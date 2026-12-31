import Foundation
import Testing
@testable import FX3Director

@Test @MainActor func connectingCameraControlsKeepsHDMIAndRechecksRecordingLocks() async throws {
    let suite = "CameraConnectionTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    let directory = TestScratch.parent.appendingPathComponent(UUID().uuidString)
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
    let frames = FrameStore()
    let camera = Camera(frames: frames)
    let d = Director(camera: camera, frames: frames, defaults: defaults, directory: directory)
    let device = DemoTetherCamera()
    let model = TetherModel(name: "Fixture", setup: "", make: { device })
    let source = CameraSource(id: "fixture", name: model.name, model: model)
    await camera.select(source, connect: false)
    try #require(camera.source == source && camera.tether.phase == .idle)

    // Use a synthetic HDMI frame without running capture device discovery.
    camera.wantsLiveView = false
    let hdmi = HDMI.Source(id: "fixture", colour: frames.colour, matched: false)
    let image = try #require(Demo.frame(ev: 0, kelvin: 5600, tick: 0))
    hdmi.deliver(image, to: frames, current: hdmi)
    let stamp = try #require(frames.stamp)
    d.preferOBS = true
    #expect(d.canConnectCamera)
    d.connectCamera(.fuji) // A click from an earlier selection.
    d.obs.streaming = true
    d.connectCamera(source)
    d.obs.streaming = false
    d.obs.recordingUnknown = true
    d.connectCamera(source)
    d.obs.recordingUnknown = false
    d.obs.commandInFlight = true
    d.connectCamera(source)
    d.obs.commandInFlight = false
    d.recorderBusy = true
    d.connectCamera(source)
    d.recorderBusy = false
    d.countdown = 1
    d.connectCamera(source)
    d.countdown = nil
    #expect(camera.tether.phase == .idle)

    d.connectCamera(source)
    #expect(camera.connecting && !d.canConnectCamera)
    for _ in 0..<100 where !camera.isReady { try? await Task.sleep(for: .milliseconds(10)) }
    #expect(camera.isReady && !d.canConnectCamera)
    #expect(!camera.wantsLiveView && !camera.tether.wantsPreview && !device.active)
    #expect(frames.stamp == stamp && d.preferOBS && !d.isRecording)
    await camera.finish()
}

@Test @MainActor func offlineCameraConnectionNeverStartsAHardwareSession() {
    let frames = FrameStore()
    let camera = Camera(frames: frames, simulatedOnly: true)
    let d = Director(camera: camera, frames: frames)
    #expect(!d.canConnectCamera)
    d.connectCamera(camera.source)
    #expect(!camera.connecting && !camera.isReady)
}

@Test @MainActor func staleConnectClickDoesNotLeaveInAppDemo() async throws {
    let suite = "CameraConnectionTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    let directory = TestScratch.parent.appendingPathComponent(UUID().uuidString)
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
    let frames = FrameStore()
    let camera = Camera(frames: frames)
    camera.wantsLiveView = false
    let d = Director(camera: camera, frames: frames, defaults: defaults, directory: directory)
    let source = camera.source
    camera.startDemo()
    let session = camera.sessionID
    #expect(camera.demo && !d.canConnectCamera)
    d.connectCamera(source) // A queued click from before entering demo.
    #expect(camera.demo && camera.sessionID == session && !camera.connecting)
    await camera.finish()
}
