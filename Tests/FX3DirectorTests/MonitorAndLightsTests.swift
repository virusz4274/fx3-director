import Foundation
import Testing
@testable import FX3Director

@Test @MainActor func hdmiLossRestoresUSBOnlyAfterConfirmedFujiStop() async throws {
    let frames = FrameStore()
    let camera = Camera(frames: frames, simulatedOnly: true)
    let hdmi = HDMI(camera: camera)
    await camera.select(.fuji, demo: true, connect: true)
    do {
        for _ in 0..<100 where frames.live == nil { try await Task.sleep(for: .milliseconds(30)) }
        let image = try #require(frames.live)
        let original = camera.sessionID
        let card = HDMI.Source(id: "capture", colour: frames.colour, matched: false)
        hdmi.select(card)
        card.deliver(image, to: frames, current: hdmi.source)
        #expect(frames.live != nil && !camera.wantsLiveView)
        hdmi.disconnected("unrelated")
        #expect(hdmi.source == card && hdmi.error == nil)
        try await camera.startRecording()
        let started = try #require(camera.recordingSince)
        hdmi.disconnected(card.id)
        #expect(hdmi.activeID == nil && hdmi.error != nil && frames.live == nil)
        #expect(camera.wantsLiveView && camera.tether.wantsPreview)
        card.deliver(image, to: frames, current: hdmi.source)
        try await Task.sleep(for: .milliseconds(180))
        #expect(camera.recordingSince == started && camera.tether.frames.image == nil && frames.live == nil)
        try await camera.stopRecording()
        for _ in 0..<100 where frames.live == nil { try await Task.sleep(for: .milliseconds(30)) }
        #expect(frames.stamp?.source == .usb(original) && frames.live != nil)
        #expect(!camera.recording && camera.sessionID == original && !camera.recordingUnknown)
        hdmi.useUSB()
        #expect(hdmi.error == nil)
    } catch {
        await camera.finish()
        throw error
    }
    await camera.finish()
}

@Test @MainActor func wledDraftBelongsToTheWindow() {
    let ui = UIState()
    ui.show(.lights)
    ui.wledAddress = "unsent"
    ui.show(.studio)
    ui.inspector = false
    ui.show(.lights)
    #expect(ui.wledAddress == "unsent")
    #expect(UIState().wledAddress.isEmpty)
}

@Test @MainActor func permissionCanOnlyBeRevokedWhileControlsAreLocked() async throws {
    let lights = StudioLighting(amaran: Amaran(), demo: true)
    defer { lights.shutdown() }
    await lights.prepareDemoLights()
    let key = try #require(lights.endpoints.first)
    lights.bind("key", to: key.id)
    lights.allowAI(true, for: "key")
    #expect(lights.bindings["key"]?.allowsAI == true)
    lights.profileBusy = { true }
    lights.isLocked = { true }
    #expect(!lights.canEditProfiles && lights.canToggleAI(for: "key"))
    lights.allowAI(false, for: "key")
    #expect(!lights.canToggleAI(for: "key"))
    lights.allowAI(true, for: "key")
    #expect(lights.bindings["key"]?.allowsAI == false)
    #expect(lights.endpoints.first?.reading == key.reading)
    lights.isLocked = { false }
    lights.profileBusy = { false }
    #expect(lights.canToggleAI(for: "key") && !lights.canToggleAI(for: "fill"))
}
