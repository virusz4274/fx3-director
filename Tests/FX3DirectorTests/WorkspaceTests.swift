import CoreGraphics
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
    manual[2] = CameraReadout(id: "whiteBalance", title: "White balance", value: "Kelvin")
    #expect(ExposureStrip.fields(manual, compact: true) == [settings[1], settings[3]])
    let unknown = [CameraReadout(id: "meter", title: "Meter", value: "Spot")]
    #expect(ExposureStrip.fields(unknown, compact: false) == unknown)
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
