import Combine
import Foundation
import StudioCore
import Testing
@testable import FX3Director

@Test @MainActor func cameraAIChoiceFollowsTheSourceAndEquipmentProfile() throws {
    let suite = "CameraAI.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let studio = StudioLighting(amaran: Amaran(), demo: false, defaults: defaults)
    let old = StudioLighting(amaran: Amaran(), demo: false, defaults: defaults)
    defer { studio.shutdown(); old.shutdown() }
    let source = CameraSource.fuji.id
    let room = studio.activeProfile.id
    #expect(studio.cameraAIEnabled(source))
    studio.setCameraAI(false, sourceID: source)
    #expect(!studio.cameraAIEnabled(source))
    #expect(studio.cameraAIEnabled(CameraSource.sony.id))
    #expect(old.profileFreshnessProblem != nil && !old.cameraAIEnabled(source))

    let reopened = StudioLighting(amaran: Amaran(), demo: false, defaults: defaults)
    defer { reopened.shutdown() }
    #expect(!reopened.cameraAIEnabled(source))
    try reopened.changeProfile(.duplicate("Other room"))
    reopened.setCameraAI(true, sourceID: source)
    #expect(reopened.cameraAIEnabled(source))
    try reopened.changeProfile(.select(room))
    #expect(!reopened.cameraAIEnabled(source))
}

@MainActor private func withCameraDemo(_ check: @MainActor (Director) async throws -> Void) async throws {
    let frames = FrameStore(), camera = Camera(frames: frames, simulatedOnly: true)
    let director = Director(camera: camera, frames: frames)
    director.speak = false
    defer { director.lighting.shutdown() }
    camera.startDemo()
    do {
        for _ in 0..<150 where frames.live == nil { try await Task.sleep(for: .milliseconds(20)) }
        try #require(frames.live != nil && camera.demo && !director.persists)
        try await check(director)
    } catch {
        await camera.finish()
        throw error
    }
    await camera.finish()
}

@Test @MainActor func cameraOptOutBlocksAIWhileManualAndLightControlsStillWork() async throws {
    try await withCameraDemo { d in
        let camera = d.camera, lights = d.lighting
        let iso = Look.Change(setting: .iso, value: "800", why: "Test")
        let before = d.proposalBaseline
        #expect(d.editableSettings.contains(.iso))
        lights.setCameraAI(false, sourceID: camera.source.id)
        #expect(d.editableSettings.isEmpty)
        #expect(d.cameraPrompt.contains("Leave changes empty") && !d.settingsText.contains("iso: now"))
        let response = #"{"note":"Ready","ready":true,"grade":"No look","changes":[{"setting":"iso","value":"800","why":"Test"}],"lights":[],"physical":[]}"#
        #expect(throws: AIError.invalidAnswer) {
            _ = try AdvisorOutput.decode(Look.self, data: Data(response.utf8), schema: d.lookSchema)
        }
        await #expect(throws: CameraError.self) {
            try await d.apply([iso], [], Grade.film.rawValue, baseline: before)
        }
        #expect(camera.value(.iso) == "400" && d.frames.grade == .off)
        let disabled = d.proposalBaseline
        lights.setCameraAI(true, sourceID: camera.source.id)
        await #expect(throws: CameraError.self) {
            try await d.apply([iso], [], Grade.off.rawValue, baseline: disabled)
        }
        lights.setCameraAI(false, sourceID: camera.source.id)
        let rehearsal = try await d.lookOnce()
        #expect(rehearsal.changes.isEmpty && camera.value(.iso) == "400")

        await lights.ledlyd.scan()
        let lamp = try #require(lights.ledlyd.available.first)
        await lights.ledlyd.add(lamp)
        let key = try #require(lights.ledlyd.endpoints.first)
        lights.bind("key", to: key.id)
        let answer = #"{"role":"key","power":null,"brightness":30,"kelvin":null,"hue":null,"saturation":null,"rgb":null,"why":"Test"}"#
        let change = try JSONDecoder().decode(ProposedLight.self, from: Data(answer.utf8))
        try await d.apply([], [change], Grade.off.rawValue, baseline: d.proposalBaseline)
        #expect(lights.ledlyd.endpoints.first?.reading.brightness == 30 && camera.value(.iso) == "400")

        try await camera.setExact(.iso, to: "640")
        var scene = d.currentRecipe(name: "Manual")
        scene.camera = ["iso": "800"]
        scene.lights = []
        _ = try await d.applyScene(d.review(scene, includesGrade: false))
        #expect(camera.value(.iso) == "800" && !d.cameraAIEnabled)
    }
}

@Test @MainActor func cameraAIRevocationStopsTheNextSetting() async throws {
    try await withCameraDemo { d in
        let camera = d.camera, source = camera.source.id
        let first = Look.Change(setting: .iris, value: "f/2.8", why: "Test")
        let second = Look.Change(setting: .iso, value: "800", why: "Test")
        d.busy = "Setting the look"
        defer { d.busy = nil }
        // The first readback is visible immediately before the next write.
        let subscription = d.$notes.dropFirst().first().sink { _ in
            d.lighting.setCameraAI(false, sourceID: source)
        }
        defer { subscription.cancel() }
        await #expect(throws: CameraError.self) {
            try await d.apply([first, second], [], Grade.film.rawValue, baseline: d.proposalBaseline)
        }
        #expect(!d.cameraAIEnabled && camera.value(.iris) == "f/2.8")
        #expect(camera.value(.iso) == "400" && d.frames.grade == .off)
    }
}
