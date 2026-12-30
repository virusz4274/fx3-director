import Foundation
import Testing
import StudioCore

/// A fixture provider that does not know about GUI state, BLE or the network.
@MainActor private final class FixtureLight: LightSession {
    let device: DeviceID
    let capabilities: LightCapabilities
    var value: LightPatch
    var generation: UInt64 = 1
    var writes: [LightPatch] = []
    var onWrite: (() -> Void)?
    var outcome: LightOutcome = .confirmed
    var connected = true

    init(_ identity: String, colour: Bool = false) {
        device = DeviceID(identity)
        capabilities = .init(power: colour, intensity: 1...100,
                             kelvin: colour ? nil : 2700...6500, kelvinStep: 100, rgb: colour)
        value = .init(power: colour ? true : nil, brightness: 20,
                      colour: colour ? .rgb(0, 0, 255) : .white(5500))
    }
    var current: LightEndpoint {
        LightEndpoint(session: SessionID(device: device, generation: generation),
                      name: "Same name", reading: value, capabilities: capabilities)
    }
    var endpoints: [LightEndpoint] { connected ? [current] : [] }
    func apply(_ change: LightPatch, to target: LightEndpoint,
               permitted: @escaping @MainActor () -> Bool) async throws -> LightReceipt {
        try target.validate(change)
        try #require(permitted())
        writes.append(change)
        value.power = change.power ?? value.power
        value.brightness = change.brightness ?? value.brightness
        value.colour = change.colour ?? value.colour
        onWrite?()
        return .init(outcome, observed: current, detail: "Fixture reply")
    }
    func close() { connected = false }
}

@MainActor private final class FixtureRig {
    let key = FixtureLight("one"), background = FixtureLight("two", colour: true)
    var locked = false
    var bindings: [String: LightBinding] = [:]
    init() {
        bindings["key"] = .init(endpoint: key.current.id)
        bindings["background"] = .init(endpoint: background.current.id, allowsAI: true)
    }
    var now: LightBaseline {
        .init(bindings: bindings, endpoints: background.endpoints + key.endpoints)
    }
    var scene: [SceneLight] {
        [.init(role: "key", change: .init(brightness: 35, colour: .white(4500))),
         .init(role: "background", change: .init(brightness: 40)),
         .init(role: "fill", change: .init(brightness: 10), required: false)]
    }
    func apply(_ plan: LightPlan) async -> LightReport {
        await plan.apply(current: { self.now }, locked: { self.locked }, sessionFor: {
            $0.device == self.key.device ? self.key : self.background
        })
    }
}

@MainActor @Test func lightingMixedRolesAndRestore() async throws {
    let rig = FixtureRig()
    let before = rig.now
    let plan = try ScenePlanner.plan(rig.scene, current: before)
    #expect(plan.omissions.count == 1)
    #expect(rig.key.writes.isEmpty && rig.background.writes.isEmpty)
    let report = await rig.apply(plan)
    try report.requireSuccess()
    #expect(report.results.map(\.receipt.outcome) == [.confirmed, .confirmed, .skipped])
    #expect(rig.key.value == .init(brightness: 35, colour: .white(4500)))
    #expect(rig.background.value == .init(power: true, brightness: 40, colour: .rgb(0, 0, 255)))
    let restore = try report.restorePlan(current: rig.now)
    #expect(rig.key.writes.count == 1)
    try await rig.apply(restore).requireSuccess()
    #expect(rig.now == before)
    #expect(throws: LightingError.self) { try report.restorePlan(current: rig.now) }
}

@MainActor @Test func lightingRestoreUsesOnlyChangedFieldsAndDevices() async throws {
    let rig = FixtureRig()
    let requests = [
        SceneLight(role: "key", change: .init(brightness: 35, colour: .white(5500))),
        SceneLight(role: "background", change: rig.background.value),
        SceneLight(role: "fill", change: .init(brightness: 10), required: false)
    ]
    let report = await rig.apply(try ScenePlanner.plan(requests, current: rig.now))
    #expect(report.hasRestorableChanges && !report.isUnchanged)
    let again = await rig.apply(try ScenePlanner.plan(requests, current: rig.now))
    #expect(!again.hasRestorableChanges && again.isUnchanged)
    rig.background.connected = false
    #expect(try report.restoreChanges(current: rig.now) == [.init(role: "key", change: .init(brightness: 20))])
    rig.key.generation += 1
    #expect(throws: LightingError.self) { try report.restoreChanges(current: rig.now) }
}

@MainActor @Test func lightingRestoreKeepsExplicitPowerOffWhenRestoringBrightness() async throws {
    let rig = FixtureRig()
    rig.background.value.power = false
    let request = SceneLight(role: "background", change: .init(power: false, brightness: 40))
    let report = await rig.apply(try ScenePlanner.plan([request], current: rig.now))
    #expect(try report.restoreChanges(current: rig.now) == [
        .init(role: "background", change: .init(power: false, brightness: 20))
    ])
}

@MainActor @Test func lightingNoWritesOnInvalidRequiredRoles() throws {
    let rig = FixtureRig()
    let key = rig.scene[0]
    for change in [LightPatch(power: false), .init(colour: .rgb(1, 2, 3)), .init(brightness: 0),
                   .init(brightness: 1.5), .init(brightness: .nan), .init(colour: .white(3801)), .init()] {
        let requests = [rig.scene[1], SceneLight(role: "key", change: change)]
        #expect(throws: LightingError.self) { try ScenePlanner.plan(requests, current: rig.now) }
    }
    #expect(throws: LightingError.self) { try ScenePlanner.plan([key, key], current: rig.now) }
    #expect(throws: LightingError.self) { try ScenePlanner.plan([key], current: rig.now, automated: true) }
    rig.bindings["background"] = rig.bindings["key"]
    #expect(throws: LightingError.self) { try ScenePlanner.plan(rig.scene, current: rig.now) }
    rig.bindings.removeAll()
    #expect(throws: LightingError.self) { try ScenePlanner.plan([key], current: rig.now) }
    #expect(rig.key.writes.isEmpty && rig.background.writes.isEmpty)
}

@MainActor @Test func lightingStaleGenerationAndReassignment() async throws {
    let rig = FixtureRig()
    let before = rig.now
    let plan = try ScenePlanner.plan(rig.scene, current: before)
    rig.background.generation += 1
    #expect(throws: LightingError.self) {
        try ScenePlanner.plan([rig.scene[1]], current: rig.now, automated: true, baseline: before)
    }
    let report = await rig.apply(plan)
    #expect(throws: LightingError.self) { try report.requireSuccess() }
    #expect(rig.key.writes.isEmpty && rig.background.writes.isEmpty)
    rig.bindings["key"] = rig.bindings.removeValue(forKey: "background")
    let swapped = try ScenePlanner.plan([.init(role: "key", change: .init(brightness: 10))], current: rig.now)
    try await rig.apply(swapped).requireSuccess()
    #expect(rig.background.writes.count == 1 && rig.key.writes.isEmpty)
}

@MainActor @Test func lightingLockAndLinkLossDoNotReplay() async throws {
    let rig = FixtureRig()
    let plan = try ScenePlanner.plan(rig.scene, current: rig.now)
    rig.locked = true
    let locked = await rig.apply(plan)
    #expect(throws: LightingError.self) { try locked.requireSuccess() }
    #expect(rig.key.writes.isEmpty && rig.background.writes.isEmpty)
    rig.locked = false
    rig.key.onWrite = { [weak rig] in rig?.key.close() }
    let report = await rig.apply(plan)
    #expect(report.results.map(\.receipt.outcome) == [.unknown, .skipped, .skipped])
    #expect(rig.key.writes.count == 1 && rig.background.writes.isEmpty)
    rig.key.connected = true
    rig.key.generation += 1
    _ = await rig.apply(plan)
    #expect(rig.key.writes.count == 1 && rig.background.writes.isEmpty)
}

@MainActor @Test func lightingAIRevocationAndAcknowledgement() async throws {
    let rig = FixtureRig()
    let before = rig.now
    let plan = try ScenePlanner.plan([rig.scene[1]], current: before, automated: true, baseline: before)
    rig.bindings["background"]?.allowsAI = false
    _ = await rig.apply(plan)
    #expect(rig.background.writes.isEmpty)
    rig.key.outcome = .acknowledged
    let report = await rig.apply(try ScenePlanner.plan(rig.scene, current: rig.now))
    #expect(!report.hasRestorableChanges && !report.isUnchanged)
    #expect(report.results.first?.receipt.outcome == .acknowledged)
    #expect(throws: LightingError.self) { try report.requireSuccess() }
    #expect(rig.background.writes.isEmpty)
    let data = try JSONEncoder().encode(before.snapshot())
    #expect(!String(decoding: data, as: UTF8.self).contains("Same name"))
    #expect(try JSONDecoder().decode([SceneLight].self, from: data) == before.snapshot())
}

@Test func lightingLegacyIsUnboundAndOptional() throws {
    let old = SceneLight.legacy(brightness: 30, kelvin: 4500, hue: 90, saturation: 0)
    #expect(old == .init(role: "key", change: .init(brightness: 30, colour: .white(4500)), required: false))
    let plan = try ScenePlanner.plan([old], current: .init(bindings: [:], endpoints: []))
    #expect(plan.omissions.count == 1)
    let off = SceneLight.legacy(brightness: 0, kelvin: 4500, hue: 0, saturation: 0)
    #expect(off.change == .init(power: false))
}
