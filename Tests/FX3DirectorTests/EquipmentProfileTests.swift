import Foundation
import StudioCore
import Testing
@testable import FX3Director

@MainActor @Test func equipmentProfilesMigratePreserveAndIsolateBindings() throws {
    let suite = "EquipmentTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let old = LightBinding(endpoint: EndpointID(device: DeviceID("fixture.old")), allowsAI: true)
    let data = try JSONEncoder().encode(["key": old])
    defaults.set(data, forKey: EquipmentProfiles.legacyKey)
    let studio = StudioLighting(amaran: Amaran(), demo: false, defaults: defaults)
    let initial = studio.activeProfile
    #expect(initial.bindings == ["key": old])
    let camera = EquipmentProfile.CameraPin(sourceID: "fixture", identity: "body")
    try studio.changeProfile(.create(" Desk ", camera: camera))
    #expect(studio.activeProfile.name == "Desk")
    #expect(studio.activeProfile.cameraSourceID == "fixture")
    #expect(studio.activeProfile.cameraIdentity == "body")
    #expect(studio.bindings["key"] == LightBinding(endpoint: old.endpoint))
    let fixture = ProfileLamp()
    studio.register(fixture)
    studio.bind("fill", to: fixture.target.id)
    studio.allowAI(true, for: "fill")
    studio.unbind("key") // The old lamp need not be connected.
    let desk = studio.activeProfile
    #expect(desk.bindings["key"] == nil && desk.bindings["fill"]?.allowsAI == true)

    try studio.changeProfile(.duplicate("Other desk"))
    let copy = studio.activeProfile
    #expect(copy.id != desk.id && copy.camera == camera)
    #expect(copy.bindings["fill"]?.allowsAI == false)
    try studio.changeProfile(.camera(nil))
    try studio.changeProfile(.rename("Lights only"))
    #expect(studio.activeProfile.camera == nil)
    try studio.changeProfile(.select(initial.id))
    #expect(studio.activeProfile == initial)
    try studio.changeProfile(.select(desk.id))
    #expect(studio.activeProfile == desk)
    #expect(fixture.writes == 0)
    let reopened = StudioLighting(amaran: Amaran(), demo: false, defaults: defaults)
    #expect(reopened.activeProfile == desk)
    #expect(reopened.profiles == studio.profiles)
    #expect(reopened.snapshot().isEmpty)
    try reopened.changeProfile(.delete(copy.id))
    #expect(try EquipmentProfiles.load(defaults).all.count == 2)
    #expect(defaults.data(forKey: EquipmentProfiles.legacyKey) == data)
}

@MainActor @Test func equipmentProfilesRejectInvalidEditsAndKeepDemoTemporary() throws {
    let suite = "EquipmentTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let studio = StudioLighting(amaran: Amaran(), demo: true, defaults: defaults)
    let first = studio.activeProfile
    try studio.changeProfile(.create("Room", camera: nil))
    let room = studio.activeProfile
    let invalid: [EquipmentChange] = [
        .rename("   "), .rename("A\nB"), .rename(first.name.uppercased()), .duplicate("room"),
        .delete(room.id), .select(UUID()), .camera(.init(sourceID: "", identity: nil))
    ]
    for edit in invalid {
        #expect(throws: LightingError.self) { try studio.changeProfile(edit) }
        #expect(studio.activeProfile == room && studio.profiles.count == 2)
    }
    #expect(defaults.object(forKey: EquipmentProfiles.key) == nil)
    let malformed = Data("invalid".utf8)
    defaults.set(malformed, forKey: EquipmentProfiles.key)
    let protected = StudioLighting(amaran: Amaran(), demo: false, defaults: defaults)
    #expect(protected.profileProblem != nil)
    #expect(throws: LightingError.self) { try protected.changeProfile(.rename("Other")) }
    #expect(defaults.data(forKey: EquipmentProfiles.key) == malformed)
}

@MainActor private final class ProfileLamp: LightSession {
    let target = LightEndpoint(session: .init(device: DeviceID("fixture.lamp"), generation: 1),
                               name: "Lamp", reading: .init(brightness: 10), capabilities: .init(intensity: 1...100))
    var endpoints: [LightEndpoint] { [target] }
    var writes = 0
    var onApply: () -> Void = {}
    func apply(_ change: LightPatch, to target: LightEndpoint,
               permitted: @escaping @MainActor () -> Bool) async throws -> LightReceipt {
        onApply()
        guard permitted() else { throw LightingError("Disabled") }
        writes += 1
        return .init(.acknowledged, detail: "Fixture")
    }
    func close() {}
}

@MainActor @Test func equipmentProfilesFailedWriteKeepsSelectionAndRevokesAIForThisSession() async throws {
    let suite = "EquipmentTests.\(UUID())"
    let prefs = try #require(RejectingLightingDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let studio = StudioLighting(amaran: Amaran(), demo: false, defaults: prefs)
    defer { studio.shutdown() }
    let lamp = ProfileLamp()
    studio.register(lamp)
    studio.bind("key", to: lamp.target.id)
    studio.allowAI(true, for: "key")
    let plan = try studio.plan([.init(role: "key", change: .init(brightness: 30))], automated: true)
    let original = studio.activeProfile
    prefs.rejectedKey = EquipmentProfiles.key
    #expect(throws: LightingError.self) { try studio.changeProfile(.duplicate("Other studio")) }
    #expect(studio.profiles == [original])
    studio.allowAI(false, for: "key")
    #expect(studio.profileFreshnessProblem != nil && !studio.canEditProfiles)
    #expect(studio.bindings["key"]?.allowsAI == false && studio.baseline.bindings.isEmpty)
    let report = await studio.apply(plan)
    #expect(throws: LightingError.self) { try report.requireSuccess() }
    #expect(lamp.writes == 0)
    #expect(try EquipmentProfiles.load(prefs).active == original)
}

@MainActor @Test func equipmentProfilesCheckCameraPinAndSelectionAcrossWindows() throws {
    let suite = "EquipmentTests.\(UUID())"
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let old = StudioLighting(amaran: Amaran(), demo: false, defaults: prefs)
    let current = StudioLighting(amaran: Amaran(), demo: false, defaults: prefs)
    defer { old.shutdown(); current.shutdown() }
    #expect(old.profileFreshnessProblem == nil)
    try current.changeProfile(.camera(.init(sourceID: "fixture", identity: "body")))
    #expect(old.activeProfile.id == current.activeProfile.id)
    #expect(old.profileFreshnessProblem != nil && !old.canEditProfiles)
    try current.changeProfile(.camera(nil))
    #expect(old.profileFreshnessProblem == nil)
    try current.changeProfile(.duplicate("Other studio"))
    #expect(old.activeProfile.id != current.activeProfile.id && old.profileFreshnessProblem != nil)
    #expect(current.profileFreshnessProblem == nil)
    #expect(StudioLighting(amaran: Amaran(), demo: true, defaults: prefs).profileFreshnessProblem == nil)
    #expect(StudioLighting(amaran: Amaran(), demo: false, defaults: nil).profileFreshnessProblem == nil)
}

@MainActor @Test func equipmentProfilesRejectStaleWritersAndRevokeLocally() throws {
    let suite = "EquipmentTests.\(UUID())"
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let old = StudioLighting(amaran: Amaran(), demo: false, defaults: prefs)
    let lamp = ProfileLamp()
    old.register(lamp)
    old.bind("key", to: lamp.target.id)
    old.allowAI(true, for: "key")
    let current = StudioLighting(amaran: Amaran(), demo: false, defaults: prefs)
    try current.changeProfile(.rename("Studio"))
    current.unbind("key")
    #expect(old.baseline.bindings.isEmpty)
    #expect(throws: LightingError.self) {
        _ = try old.plan([.init(role: "key", change: .init(brightness: 30))], automated: true)
    }
    let data = prefs.data(forKey: EquipmentProfiles.key)
    #expect(throws: LightingError.self) { try old.changeProfile(.rename("Outdated")) }
    old.allowAI(false, for: "key")
    #expect(old.profileProblem != nil && old.bindings["key"]?.allowsAI == false)
    #expect(prefs.data(forKey: EquipmentProfiles.key) == data)
    #expect(try EquipmentProfiles.load(prefs).active == current.activeProfile)
    old.shutdown()
    current.shutdown()
}

@MainActor @Test func equipmentProfilesLockDuringTakesAndLightChanges() async throws {
    let studio = StudioLighting(amaran: Amaran(), demo: true)
    let lamp = ProfileLamp()
    studio.register(lamp)
    studio.bind("key", to: lamp.target.id)
    let saved = studio.activeProfile
    let attempt = {
        #expect(throws: LightingError.self) { try studio.changeProfile(.duplicate("Other")) }
        studio.bind("fill", to: lamp.target.id)
        studio.unbind("key")
        studio.allowAI(true, for: "key")
        #expect(studio.activeProfile == saved)
    }
    studio.isLocked = { true }
    attempt()
    studio.isLocked = { false }
    studio.profileBusy = { true }
    attempt()
    studio.profileBusy = { false }
    lamp.onApply = attempt
    await studio.edit(.init(brightness: 20), on: lamp.target)
    let plan = try studio.plan([.init(role: "key", change: .init(brightness: 40))])
    _ = await studio.apply(plan)
    lamp.onApply = {}
    #expect(lamp.writes == 2 && studio.canEditProfiles)
    try studio.changeProfile(.duplicate("Other"))
    #expect(studio.profiles.count == 2)
}
