import Foundation
import StudioCore
import Testing
@testable import FX3Director

@MainActor private final class SetupLamps: LightSession {
    var endpoints: [LightEndpoint]
    init(count: Int = 2) {
        endpoints = (0..<count).map { index in
            .init(session: .init(device: DeviceID("private-id-\(index)"), generation: 1),
                  name: "Room lamp", reading: .init(brightness: Double(index + 20)),
                  capabilities: .init(intensity: 1...100))
        }
    }
    func apply(_ change: LightPatch, to target: LightEndpoint,
               permitted: @escaping @MainActor () -> Bool) async throws -> LightReceipt {
        Issue.record("Saving or reviewing a setup must never change a lamp.")
        return .init(.failed, detail: "Unexpected write")
    }
    func close() {}
}

@MainActor private func withSetup(_ run: (Director, SetupLamps, UserDefaults, URL) throws -> Void) throws {
    let suite = "SetupTest.\(UUID())"
    let prefs = try #require(UserDefaults(suiteName: suite))
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let frames = FrameStore()
    let director = Director(camera: Camera(frames: frames), frames: frames, defaults: prefs, directory: folder)
    let devices = SetupLamps()
    director.lighting.register(devices)
    defer {
        director.lighting.shutdown()
        prefs.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }
    try run(director, devices, prefs, folder)
}

@Test @MainActor func setupIncludesConnectedLightsOnSaveAndSurvivesRestart() throws {
    try withSetup { director, devices, prefs, folder in
        let lights = director.lighting
        let first = devices.endpoints[0].id
        let second = devices.endpoints[1].id
        lights.allowAI(false, for: first)
        let draft = try director.captureScene(suggestRoles: true)
        #expect(draft.name == "My setup" && draft.recipe.sceneLights.count == 2)
        #expect(draft.summary.contains("2 lights") && draft.warnings.isEmpty)
        #expect(lights.bindings.isEmpty && director.sceneLibrary.scenes.isEmpty)
        #expect(try EquipmentProfiles.load(prefs).active.bindings.isEmpty)
        let saved = try director.saveSetup(draft)
        #expect(lights.bindings["key"] == LightBinding(endpoint: first, allowsAI: false))
        #expect(lights.bindings["fill"] == LightBinding(endpoint: second, allowsAI: true))
        #expect(director.review(saved.recipe, includesGrade: true).problems.isEmpty)
        #expect(try EquipmentProfiles.load(prefs).active == lights.activeProfile)
        #expect(try director.captureScene(suggestRoles: true).name == "My setup 2")
        let file = folder.appendingPathComponent("scenes.v1.json")
        let stored = try String(contentsOf: file, encoding: .utf8)
        #expect(!stored.contains("private-id") && !stored.contains("Room lamp") && !stored.contains("allowsAI"))
        _ = try director.sceneLibrary.duplicate(saved.id)
        #expect(SceneLibrary(directory: folder).lastSetup == saved)
        let reopened = StudioLighting(amaran: Amaran(), demo: false, defaults: prefs)
        defer { reopened.shutdown() }
        reopened.register(SetupLamps())
        #expect(reopened.snapshot() == saved.recipe.sceneLights)
        #expect(!reopened.activeProfile.allowsAI(for: first))
    }
}

@Test @MainActor func setupReservesOfflineRolesAndNeverBindsExcludedLights() throws {
    try withSetup { d, lamps, _, _ in
        let first = lamps.endpoints.removeFirst()
        d.lighting.bind("key", to: lamps.endpoints[0].id)
        let prior = d.lighting.bindings
        lamps.endpoints = [first]
        var draft = try d.captureScene(suggestRoles: true)
        #expect(draft.suggestedLights["fill"] == first && draft.warnings.contains { $0.contains("Key") })
        draft.patches.removeValue(forKey: "fill")
        let item = try d.saveSetup(draft)
        #expect(item.recipe.sceneLights.isEmpty && prior == d.lighting.bindings)
        let other = SetupLamps(count: 10)
        lamps.endpoints = other.endpoints
        let full = try d.captureScene(suggestRoles: true)
        #expect(full.recipe.sceneLights.count == 8 && full.warnings.contains { $0.contains("eight") })
    }
}

@Test @MainActor func updatingSetupWarnsBeforeDroppingAMissingLight() throws {
    try withSetup { d, lamps, _, _ in
        let replacement = lamps.endpoints.removeLast()
        let old = try d.saveSetup(d.captureScene(suggestRoles: true))
        d.lighting.unbind("key")
        lamps.endpoints = [replacement]
        let update = try d.captureScene(replacing: old, suggestRoles: true)
        #expect(update.suggestedLights["fill"] == replacement)
        #expect(update.recipe.sceneLights.isEmpty && update.removals.contains { $0.contains("Key") })
        #expect(d.lighting.bindings.isEmpty && d.sceneLibrary.lastSetup == old)
        lamps.endpoints = []
        let empty = try d.captureScene(suggestRoles: true)
        #expect(empty.warnings.contains { $0.contains("Only the monitor look") })
    }
}

@Test @MainActor func failedSetupAndStaleDraftLeaveAssignmentsAndPriorSceneIntact() throws {
    try withSetup { d, lamps, prefs, folder in
        let old = try d.sceneLibrary.save(recipe: Recipe.day[1], includesGrade: true)
        let previous = d.lighting.activeProfile
        var draft = try d.captureScene(suggestRoles: true)
        draft.name = old.recipe.name
        #expect(throws: CameraError.self) { try d.saveSetup(draft) }
        #expect(try EquipmentProfiles.load(prefs).active == previous)
        draft.name = "New"
        lamps.endpoints.removeFirst()
        #expect(throws: LightingError.self) { try d.saveSetup(draft) }
        #expect(d.lighting.activeProfile == previous)
        #expect(SceneLibrary(directory: folder).scenes == [old])
        let refreshed = try d.captureScene(suggestRoles: true)
        try d.lighting.changeProfile(.duplicate("Other"))
        #expect(throws: LightingError.self) { try d.saveSetup(refreshed) }
        #expect(d.lighting.bindings.isEmpty && d.sceneLibrary.scenes == [old])
    }
}

@Test @MainActor func temporaryAIAliasesArePrivateAndOptOutFollowsTheLight() async throws {
    let suite = "UnassignedLights.\(UUID())"
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let studio = StudioLighting(amaran: Amaran(), demo: false, defaults: prefs)
    let lamps = SetupLamps()
    studio.register(lamps)
    defer { studio.shutdown() }
    let first = lamps.endpoints[0].id
    #expect(studio.advice.contains("light1") && studio.advice.contains("light2"))
    #expect(!studio.advice.contains("Room lamp") && !studio.schema.contains("private-id"))
    #expect(studio.snapshot().isEmpty)
    let proposal = try JSONDecoder().decode(ProposedLight.self, from: Data(
        #"{"role":"light1","power":null,"brightness":30,"kelvin":null,"hue":null,"saturation":null,"rgb":null,"why":"test"}"#.utf8))
    let original = studio.aiBaseline
    let plan = try studio.plan([proposal], baseline: original)
    #expect(throws: LightingError.self) { try studio.plan([proposal.request]) }
    lamps.endpoints.reverse()
    #expect(throws: LightingError.self) { try studio.plan([proposal], baseline: original) }
    lamps.endpoints.reverse()
    studio.allowAI(false, for: first)
    #expect(!studio.advice.contains("light1") && studio.advice.contains("light2"))
    let result = await studio.apply(plan)
    #expect(throws: LightingError.self) { try result.requireSuccess() }
    let reopened = StudioLighting(amaran: Amaran(), demo: false, defaults: prefs)
    defer { reopened.shutdown() }
    reopened.register(SetupLamps())
    #expect(!reopened.activeProfile.allowsAI(for: first))
    reopened.bind("key", to: first)
    reopened.bind("background", to: first)
    #expect(reopened.bindings["background"]?.allowsAI == false)
    reopened.unbind("background")
    #expect(!reopened.activeProfile.allowsAI(for: first))
    reopened.allowAI(true, for: first)
    #expect(reopened.advice.contains("light1"))
}

@Test @MainActor func demoSetupsRecogniseKeyAndBacklightAndUseNoRealStorage() async throws {
    let frames = FrameStore()
    let d = Director(camera: Camera(frames: frames, simulatedOnly: true), frames: frames)
    defer { d.lighting.shutdown() }
    await d.lighting.prepareDemoLights()
    let before = d.lighting.endpoints
    let draft = try d.captureScene(suggestRoles: true)
    #expect(draft.suggestedLights["key"]?.name == "Key light")
    #expect(draft.suggestedLights["background"]?.name == "Backlight")
    let item = try d.saveSetup(draft)
    #expect(item.recipe.sceneLights.count == 2 && d.lighting.endpoints == before)
    #expect(d.lighting.bindings.values.allSatisfy { $0.allowsAI })
    #expect(!d.persists && !d.camera.isReady && !d.obs.isReady)
}
