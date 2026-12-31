import CoreGraphics
import Foundation
import Testing
@testable import FX3Director

@Test @MainActor func portraitGuideFitsPreviewAndStaysCentred() {
    for size in [CGSize(width: 1280, height: 720), CGSize(width: 640, height: 480),
                 CGSize(width: 300, height: 700), CGSize(width: 1080, height: 1920)] {
        let guide = Viewer.portraitRect(in: size)
        #expect(guide.midX == size.width / 2)
        #expect(guide.midY == size.height / 2)
        #expect(abs(guide.width / guide.height - 9.0 / 16) < 0.001)
        #expect(CGRect(origin: .zero, size: size).contains(guide))
    }
}

@Test @MainActor func exposureStripKeepsActualCameraFieldsAndAdaptsToWhiteBalance() {
    let settings = [
        CameraReadout(id: "mode", title: "Mode", value: "Movie M"),
        CameraReadout(id: "iso", title: "ISO", value: "400", choices: ["200", "400"]),
        CameraReadout(id: "wb", title: "White balance", value: "Auto"),
        CameraReadout(id: "kelvin", title: "Temperature", value: "5600K")
    ]
    #expect(ExposureStrip.fields(settings, compact: false) == Array(settings.prefix(3)))
    #expect(ExposureStrip.fields(settings, compact: true) == [settings[1], settings[2]])
    var manual = settings
    manual[2] = CameraReadout(id: "whiteBalance", title: "White balance", value: "Kelvin", choices: ["Kelvin", "Auto"])
    #expect(ExposureStrip.fields(manual, compact: true) == [settings[1], settings[3]])
    #expect(ExposureStrip.balanceMode(for: manual[3], in: manual) == manual[2])
    #expect(ExposureStrip.balanceMode(for: settings[3], in: settings) == nil)
    #expect(ExposureStrip.balanceMode(for: manual[1], in: manual) == nil)
    let unknown = [CameraReadout(id: "meter", title: "Meter", value: "Spot")]
    #expect(ExposureStrip.fields(unknown, compact: false) == unknown)
}

@Test @MainActor func kelvinStripCanChangeModeEvenWithReadOnlyTemperature() async throws {
    let frames = FrameStore()
    let camera = Camera(frames: frames, simulatedOnly: true)
    let d = Director(camera: camera, frames: frames)
    camera.wantsLiveView = false
    camera.startDemo()
    let locked = try #require(camera.row("kelvin"))
    let inline = CameraControl(field: locked, director: d, inline: true)
    #expect(!inline.editable && inline.guidance.contains("Choose Kelvin"))
    try await camera.setExact(.wb, to: "Kelvin")
    let settings = camera.settings
    for compact in [true, false] {
        let fields = ExposureStrip.fields(settings, compact: compact)
        var temperature = try #require(fields.first { $0.key == "kelvin" })
        #expect(!temperature.choices.isEmpty)
        let mode = try #require(ExposureStrip.balanceMode(for: temperature, in: settings))
        #expect(mode.choices.contains("Auto") && mode.session == camera.sessionID)
        temperature.choices = []
        let strip = CameraControl(field: temperature, director: d, inline: false, balanceMode: mode)
        #expect(strip.editable && strip.guidance.contains("Temperature is read only"))
        #expect(!CameraControl(field: temperature, director: d, inline: true).editable)
    }
    let kelvin = try #require(camera.row("kelvin"))
    let mode = try #require(ExposureStrip.balanceMode(for: kelvin, in: settings))
    _ = try await camera.set(mode, to: "Auto")
    #expect(camera.value(.wb) == "Auto")
    try await camera.startRecording()
    #expect(inline.guidance.contains("locked during recording"))
    try await camera.stopRecording()
    await camera.finish()
}

@Test @MainActor func unchangedCameraReadingReflectsTheCurrentRecorderLock() async throws {
    let frames = FrameStore()
    let camera = Camera(frames: frames, simulatedOnly: true)
    let d = Director(camera: camera, frames: frames)
    camera.wantsLiveView = false
    camera.startDemo()
    let iso = try #require(camera.row("iso"))
    func control() -> CameraControl { CameraControl(field: iso, director: d, inline: true) }
    #expect(control().canAdjust)
    d.obs.streaming = true
    #expect(!control().canAdjust)
    d.obs.streaming = false
    d.obs.recordingUnknown = true
    #expect(!control().canAdjust)
    d.obs.recordingUnknown = false
    #expect(control().canAdjust)
    await camera.finish()
}

@Test @MainActor func openingInspectorPreservesUnsentRequestAndGuides() {
    let ui = UIState()
    ui.ask = "unsent"
    ui.portrait = true
    ui.inspector = false
    ui.show(.lights)
    #expect(ui.inspector && ui.section == .lights)
    ui.show(.director)
    #expect(ui.ask == "unsent" && ui.portrait)
}

@Test @MainActor func prompterReturnsToTheLastSettingsTab() throws {
    let suite = "WorkspaceTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let ui = UIState(defaults: defaults)
    ui.show(.lights)
    ui.togglePrompter()
    #expect(ui.isShowingPrompter)
    #expect(UIState(defaults: defaults).section == .lights)
    ui.inspector = false
    ui.togglePrompter()
    #expect(ui.isShowingPrompter)
    ui.togglePrompter()
    #expect(ui.inspector && ui.section == .lights)
    ui.show(.prompter)
    ui.show(.director)
    ui.togglePrompter()
    ui.togglePrompter()
    #expect(ui.section == .director)
}

@Test @MainActor func workspaceReopensWithDisplayChoicesButNoPrivateDrafts() throws {
    let suite = "WorkspaceTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let ui = UIState(defaults: defaults)
    #expect(ui.guides && !ui.portrait && ui.prompter && ui.inspector && ui.section == .studio)
    ui.guides = false
    ui.portrait = true
    ui.prompter = false
    ui.show(.lights)
    ui.inspector = false
    ui.ask = "Private draft"
    ui.wledAddress = "Unsent address"
    ui.showLibrary = true
    ui.dismissedNote = UUID()
    let restored = UIState(defaults: try #require(UserDefaults(suiteName: suite)))
    #expect(!restored.guides && restored.portrait && !restored.prompter)
    #expect(!restored.inspector && restored.section == .lights)
    #expect(restored.ask.isEmpty && restored.wledAddress.isEmpty)
    #expect(!restored.showLibrary && restored.dismissedNote == nil)
    restored.show(.output)
    let reopened = UIState(defaults: defaults)
    #expect(reopened.inspector && reopened.section == .output)
}

@Test @MainActor func workspaceDemosAndSnapshotsLeaveDisplayChoicesAlone() throws {
    let suite = "WorkspaceTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let ui = UIState(defaults: defaults)
    ui.show(.director)
    ui.portrait = true
    let demo = UIState(defaults: defaults, demo: true)
    let snapshot = UIState(defaults: defaults, offline: true)
    #expect(demo.section == .lights && snapshot.section == .studio)
    #expect(!demo.portrait && !snapshot.portrait)
    ui.setDemo(true)
    for rehearsal in [demo, snapshot, ui] {
        rehearsal.show(.output)
        rehearsal.portrait = false
        rehearsal.guides = false
    }
    ui.setDemo(false)
    #expect(ui.section == .director && ui.portrait && ui.guides)
    defaults.set("Unknown", forKey: "workspace.section")
    let fallback = UIState(defaults: defaults)
    #expect(fallback.section == .studio && fallback.portrait)
}

@Test @MainActor func offlineInspectorSharesDemoRigAndDoesNotDuplicateLamps() async throws {
    let lighting = StudioLighting(amaran: Amaran(), demo: true)
    defer { lighting.shutdown() }
    await lighting.prepareDemoLights()
    let ids = lighting.endpoints.map(\.id)
    #expect(ids.count == 2)
    await lighting.prepareDemoLights()
    #expect(lighting.endpoints.map(\.id) == ids)
    #expect(lighting.ledlyd.lamps.first?.supportsColour == false)
    #expect(lighting.ledlyd.lamps.last?.supportsColour == true)
}
