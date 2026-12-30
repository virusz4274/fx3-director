import Foundation
import StudioCore
import SwiftUI
import Testing
@testable import FX3Director

@Test @MainActor func closingSceneEditorIgnoresLateFieldCommits() throws {
    let library = LibraryState()
    library.editing = SceneDraft(Recipe.day[0])
    let first = try #require(library.editorBinding)
    first.wrappedValue.name = "Morning"
    #expect(library.editing?.name == "Morning")
    let field = try #require(library.editorBinding)
    library.editing = nil
    #expect(field.wrappedValue.name == "Morning")
    field.wrappedValue.name = "Cancelled"
    #expect(library.editing == nil)

    library.editing = SceneDraft(Recipe.night[0])
    let next = try #require(library.editorBinding)
    next.wrappedValue.name = "Evening"
    field.wrappedValue.name = "Late write"
    #expect(library.editing?.name == "Evening")
    let scene = NamedScene(id: UUID(), recipe: next.wrappedValue.recipe, includesGrade: true)
    library.choose(scene)
    next.wrappedValue.name = "Already saved"
    #expect(library.selected == scene.id && library.editing == nil)
}

/// Both lamps present the same display name. Only role bindings may select them.
@MainActor private final class SceneLamp: LightSession {
    let device: DeviceID
    let capabilities: LightCapabilities
    var reading: LightPatch
    var generation: UInt64 = 1
    var connected = true
    var fail = false
    var writes = [LightPatch]()

    init(_ id: String, rgb: Bool = false) {
        device = DeviceID(id)
        capabilities = .init(power: rgb, intensity: 1...100, kelvin: rgb ? nil : 2700...6500, kelvinStep: 100, rgb: rgb)
        reading = .init(power: rgb ? true : nil, brightness: 20, colour: rgb ? .rgb(10, 50, 130) : .white(4500))
    }
    var current: LightEndpoint {
        .init(session: .init(device: device, generation: generation), name: "Lamp", reading: reading, capabilities: capabilities)
    }
    var endpoints: [LightEndpoint] { connected ? [current] : [] }
    func close() { connected = false }
    func apply(_ change: LightPatch, to target: LightEndpoint,
               permitted: @escaping @MainActor () -> Bool) async throws -> LightReceipt {
        try #require(target == current && permitted())
        try target.validate(change)
        writes.append(change)
        if fail { return .init(.unknown, detail: "Missing readback") }
        reading.power = change.power ?? reading.power
        reading.brightness = change.brightness ?? reading.brightness
        reading.colour = change.colour ?? reading.colour
        return .init(.confirmed, observed: current, detail: "Confirmed")
    }
}

@MainActor private func withSceneRig(_ test: @MainActor (Director, SceneLamp, SceneLamp) async throws -> Void) async throws {
    let frames = FrameStore(), camera = Camera(frames: frames, simulatedOnly: true)
    let d = Director(camera: camera, frames: frames)
    d.speak = false
    defer { d.lighting.shutdown() }
    do {
        await camera.select(.fuji, demo: true, connect: false)
        camera.wantsLiveView = false
        camera.startDemo()
        for _ in 0..<150 where !camera.isReady || camera.busy { try await Task.sleep(for: .milliseconds(20)) }
        try #require(camera.isReady && camera.demo && !camera.busy && !d.persists)
        let key = SceneLamp("white"), back = SceneLamp("colour", rgb: true)
        d.lighting.register(key)
        d.lighting.register(back)
        d.lighting.bind("key", to: key.current.id)
        d.lighting.bind("background", to: back.current.id)
        try await test(d, key, back)
        #expect(!camera.recording && !d.obs.isReady && d.busy == nil)
    } catch {
        await camera.finish()
        throw error
    }
    await camera.finish()
}

@Test @MainActor func namedSceneRoundTripAndExplicitRestore() async throws {
    try await withSceneRig { d, key, back in
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let originalKey = key.reading, originalBack = back.reading
        d.frames.grade = .film
        var recipe = d.currentRecipe(name: "Evening")
        try #require(recipe.camera["iso"] == "Auto" && recipe.sceneLights.count == 2)
        recipe.lights = recipe.sceneLights + [.init(role: "fill", change: .init(brightness: 12), required: false)]
        let saved = try SceneLibrary(directory: directory).save(recipe: recipe, includesGrade: true)
        let reopened = try #require(SceneLibrary(directory: directory).scenes.first { $0.id == saved.id })
        #expect(reopened.recipe == saved.recipe && reopened.includesGrade)
        try await d.camera.setExact(.iso, to: "400")
        d.frames.grade = .off
        key.reading = .init(brightness: 5, colour: .white(3300))
        back.reading = .init(power: false, brightness: 50, colour: .rgb(0, 0, 0))
        let beforeKey = key.reading, beforeBack = back.reading
        back.connected = false
        let blocked = d.review(reopened.recipe, includesGrade: true)
        #expect(!blocked.problems.isEmpty)
        await #expect(throws: CameraError.self) { try await d.applyScene(blocked) }
        #expect(d.camera.value(.iso) == "400" && d.frames.grade == .off && key.writes.isEmpty && back.writes.isEmpty)
        back.connected = true
        let preview = d.review(reopened.recipe, includesGrade: true)
        try #require(preview.problems.isEmpty && !preview.warnings.isEmpty)
        let iso = try #require(preview.changes.first { $0.setting == "ISO" })
        #expect(iso.current == "400" && iso.requested == "Auto")
        let light = try #require(preview.changes.first { $0.setting.hasPrefix("Key · ") })
        #expect(light.current == beforeKey.summary && light.requested == originalKey.summary)
        let report = try await d.applyScene(preview)
        #expect(report.contains { $0.contains("fill") })
        #expect(d.camera.value(.iso) == "Auto" && d.frames.grade == .film)
        #expect(key.reading == originalKey && back.reading == originalBack)
        let restore = try d.reviewRecovery()
        #expect(restore.recipe.camera == ["iso": "400"] && restore.includesGrade)
        _ = try await d.applyScene(restore)
        #expect(d.camera.value(.iso) == "400" && d.frames.grade == .off)
        #expect(key.reading == beforeKey && back.reading == beforeBack && d.sceneRecovery == nil)
        #expect(!d.lighting.canRestore)
    }
}

@Test @MainActor func staleScenePreviewOrDifferentCameraProfileBlocksWrites() async throws {
    try await withSceneRig { d, key, back in
        var recipe = d.currentRecipe(name: "Camera")
        recipe.camera = ["iso": "800"]
        let stale = d.review(recipe, includesGrade: false)
        try #require(stale.problems.isEmpty)
        key.generation += 1
        await #expect(throws: CameraError.self) { try await d.applyScene(stale) }
        recipe.lights = []
        let oldProfile = d.review(recipe, includesGrade: false)
        try d.lighting.changeProfile(.create("Other desk", camera: nil))
        await #expect(throws: CameraError.self) { try await d.applyScene(oldProfile) }
        for pin in [EquipmentProfile.CameraPin(sourceID: CameraSource.sony.id, identity: nil),
                    .init(sourceID: CameraSource.fuji.id, identity: "another-body")] {
            try d.lighting.changeProfile(.camera(pin))
            let mismatch = d.review(recipe, includesGrade: false)
            #expect(!mismatch.problems.isEmpty)
            await #expect(throws: CameraError.self) { try await d.applyScene(mismatch) }
        }
        #expect(d.camera.value(.iso) == "Auto" && key.writes.isEmpty && back.writes.isEmpty)
    }
}

@Test @MainActor func repeatingScenePreservesRealRestoreAndIgnoresUnchangedLamp() async throws {
    try await withSceneRig { d, key, back in
        var recipe = d.currentRecipe(name: "Repeated setup")
        recipe.camera = ["iso": "400"]
        recipe.grade = .film
        recipe.lights = [.init(role: "key", change: .init(brightness: 35, colour: .white(4500))),
                         .init(role: "background", change: back.reading)]
        _ = try await d.applyScene(d.review(recipe, includesGrade: true))
        let first = try #require(d.sceneRecovery)
        _ = try await d.applyScene(d.review(recipe, includesGrade: true))
        #expect(d.sceneRecovery === first)
        back.connected = false
        recipe.lights = []
        _ = try await d.applyScene(d.review(recipe, includesGrade: true))
        #expect(d.sceneRecovery === first)
        let restore = try d.reviewRecovery()
        #expect(restore.recipe.sceneLights == [.init(role: "key", change: .init(brightness: 20))])
        _ = try await d.applyScene(restore)
        #expect(d.camera.value(.iso) == "Auto" && d.frames.grade == .off)
        #expect(key.reading.brightness == 20 && d.sceneRecovery == nil)
    }
}

@Test @MainActor func uncertainSceneDoesNotReviveEarlierRestore() async throws {
    try await withSceneRig { d, key, _ in
        var recipe = d.currentRecipe(name: "Repeated light")
        recipe.camera = [:]
        recipe.lights = [.init(role: "key", change: .init(brightness: 30))]
        _ = try await d.applyScene(d.review(recipe, includesGrade: false))
        #expect(d.sceneRecovery != nil)
        key.fail = true
        await #expect(throws: LightingError.self) { try await d.applyScene(d.review(recipe, includesGrade: false)) }
        #expect(d.sceneRecovery == nil)
    }
}

@Test @MainActor func applyingIdenticalQuickSetTwiceKeepsLightRestore() async throws {
    try await withSceneRig { d, key, _ in
        var recipe = d.currentRecipe(name: "Repeated quick set")
        recipe.camera = [:]
        recipe.lights = [.init(role: "key", change: .init(brightness: 30))]
        try await d.apply(recipe)
        try await d.apply(recipe)
        #expect(d.lighting.canRestore && key.reading.brightness == 30)
        await d.lighting.restore()
        #expect(key.reading.brightness == 20 && !d.lighting.canRestore)
    }
}

@Test(arguments: [false, true]) @MainActor func partialSceneRecoveryChecksReadback(interveningEdit: Bool) async throws {
    try await withSceneRig { d, key, back in
        var recipe = d.currentRecipe(name: "Partial")
        recipe.camera = ["iso": "800"]
        recipe.lights = [.init(role: "key", change: .init(brightness: 30)),
                         .init(role: "background", change: .init(brightness: 50))]
        back.fail = true
        let checked = d.review(recipe, includesGrade: false)
        await #expect(throws: LightingError.self) { try await d.applyScene(checked) }
        try #require(d.camera.value(.iso) == "800" && key.reading.brightness == 30 && back.writes.count == 1)
        let recovery = try d.reviewRecovery()
        #expect(recovery.recipe.sceneLights == [.init(role: "key", change: .init(brightness: 20))])
        if interveningEdit {
            key.reading.brightness = 41
            await #expect(throws: LightingError.self) { try await d.applyScene(recovery) }
            #expect(d.camera.value(.iso) == "800" && key.writes.count == 1 && key.reading.brightness == 41)
        } else {
            _ = try await d.applyScene(recovery)
            #expect(d.camera.value(.iso) == "Auto" && key.reading.brightness == 20)
        }
        #expect(back.writes.count == 1)
    }
}

@Test @MainActor func selectiveRecallPreservesOmittedLookAndDevices() async throws {
    try await withSceneRig { d, key, back in
        var recipe = d.currentRecipe(name: "Selective")
        recipe.camera = ["iso": "400"]
        recipe.lights = []
        d.frames.grade = .night
        d.frames.adjust = Adjust(warmth: 10)
        let look = d.currentLook
        _ = try await d.applyScene(d.review(recipe, includesGrade: false))
        #expect(d.camera.value(.iso) == "400" && key.writes.isEmpty && back.writes.isEmpty && d.currentLook == look)
        recipe.camera = [:]
        let gradeOnly = d.review(recipe, includesGrade: true)
        try #require(gradeOnly.problems.isEmpty)
        await d.camera.finish()
        await #expect(throws: CameraError.self) { try await d.applyScene(gradeOnly) }
        recipe.lights = [.init(role: "key", change: .init(brightness: 25))]
        _ = try await d.applyScene(d.review(recipe, includesGrade: false))
        #expect(!d.camera.isReady && key.reading.brightness == 25 && back.writes.isEmpty && d.currentLook == look)
    }
}

@Test @MainActor func sceneDraftMasksPersistWhenUpdatingFromTheRig() async throws {
    try await withSceneRig { d, key, back in
        var draft = try d.captureScene()
        draft.name = "Key intensity"
        draft.cameraKeys = []
        draft.includesGrade = false
        draft.patches = ["key": .init(brightness: key.reading.brightness)]
        draft.required.remove("key")
        let saved = try d.sceneLibrary.save(recipe: draft.recipe, includesGrade: draft.includesGrade)
        #expect(saved.recipe.camera.isEmpty && saved.recipe.cameraProfile == nil)
        #expect(saved.recipe.sceneLights == [.init(role: "key", change: .init(brightness: 20), required: false)])
        key.reading = .init(brightness: 34, colour: .white(3200))
        back.connected = false
        let updated = try d.captureScene(replacing: saved)
        #expect(updated.warnings.contains { $0.contains("Background") })
        #expect(updated.cameraKeys.isEmpty && !updated.includesGrade)
        #expect(updated.recipe.sceneLights == [.init(role: "key", change: .init(brightness: 34), required: false)])
        _ = try await d.applyScene(d.review(saved.recipe, includesGrade: false))
        #expect(key.reading == .init(brightness: 20, colour: .white(3200)))
        #expect(back.writes.isEmpty)
        d.countdown = 3
        #expect(throws: CameraError.self) { try d.captureScene() }
        #expect(!d.review(saved.recipe, includesGrade: false).problems.isEmpty)
        d.countdown = nil
    }
}

@Test @MainActor func switchingToKelvinAcrossCamerasUsesTheVerifiedUnitAndRestoresAuto() async throws {
    try await withSceneRig { d, _, _ in
        try await d.camera.setExact(.wb, to: "Auto")
        let captured = d.currentRecipe(name: "Automatic")
        #expect(captured.camera["wb"] == "Auto" && captured.camera["kelvin"] == nil)
        var portable = Recipe.day[0].portable
        portable.camera = ["kelvin": "4500K"]
        portable.lights = []
        let review = d.review(portable, includesGrade: false)
        try #require(review.problems.isEmpty && review.cameraTargets["wb"] == "Kelvin")
        let result = try await d.applyScene(review)
        #expect(d.camera.value(.kelvin) == "4500 K" && result.contains { $0.contains("4500 K") })
        let restore = try d.reviewRecovery()
        #expect(restore.recipe.camera == ["wb": "Auto"])
        _ = try await d.applyScene(restore)
        #expect(d.camera.value(.wb) == "Auto")
    }
}
