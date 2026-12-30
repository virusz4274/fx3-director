import Combine
import Foundation
import StudioCore

/// The studio and the integrated LEDLYD window share ownership. Demo and
/// standalone launches never open the real Desktop, BLE or HTTP transports.
@MainActor final class StudioLighting: ObservableObject {
    let amaran: Amaran
    let ledlyd: LEDLYDRig
    let demo: Bool
    var isLocked: @MainActor () -> Bool = { false }
    var profileBusy: @MainActor () -> Bool = { false }
    @Published private var equipment = EquipmentProfiles()
    @Published private(set) var profileProblem: String?
    var activeProfile: EquipmentProfile { equipment.active }
    var profiles: [EquipmentProfile] { equipment.all }
    var bindings: [String: LightBinding] { activeProfile.bindings }
    @Published private(set) var wled: [WLEDController] = []
    @Published var status = ""
    @Published private(set) var connecting = false
    @Published private var previousScene: LightReport?
    private var sessions: [any LightSession] = []
    private var observations = Set<AnyCancellable>()
    private var lampObservations = Set<AnyCancellable>()
    private let defaults: UserDefaults?
    private var closed = false
    @Published private var active = Set<DeviceID>()
    @Published private var pendingScenes = 0
    static let roles = ["key", "fill", "background", "rim", "hair", "accent", "practical", "ambient"]

    init(amaran: Amaran, demo: Bool, defaults: UserDefaults? = .standard) {
        self.amaran = amaran
        self.demo = demo
        self.defaults = demo ? nil : defaults
        ledlyd = LEDLYDRig {
            LEDLYDController(makeTransport: {
                if demo { return DemoLEDLYD() }
                return LEDLYDBluetooth()
            }, defaults: demo ? nil : defaults)
        }
        do { equipment = try EquipmentProfiles.load(self.defaults) }
        catch {
            profileProblem = "Could not read equipment profiles. The saved data was left unchanged."
            status = profileProblem ?? ""
        }
        register(ledlyd)
        if !demo {
            register(amaran)
            amaran.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &observations)
        }
        ledlyd.$lamps.sink { [weak self] lamps in
            guard let self else { return }
            self.lampObservations.removeAll()
            for lamp in lamps {
                lamp.isLocked = { [weak self] in self?.isLocked() ?? true }
                lamp.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
                    .store(in: &self.lampObservations)
            }
            self.objectWillChange.send()
        }.store(in: &observations)
    }

    func register(_ session: any LightSession) {
        guard !closed, !sessions.contains(where: { $0 === session }) else { return }
        sessions.append(session)
        objectWillChange.send()
    }

    var endpoints: [LightEndpoint] { sessions.flatMap(\.endpoints) }
    var baseline: LightBaseline { .init(bindings: bindings, endpoints: endpoints) }
    func snapshot() -> [SceneLight] { baseline.snapshot() }

    func name(for endpoint: LightEndpoint) -> String {
        let name: String
        if let lamp = ledlyd.lamps.first(where: { $0.endpoint?.id == endpoint.id }),
           let id = lamp.device?.id.uuidString, let saved = defaults?.dictionary(forKey: "LEDLYD.lightNames")?[id] as? String,
           !saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            name = saved
        } else { name = endpoint.name }
        let hint = String(endpoint.id.device.rawValue.suffix(4))
        return "\(name) · \(hint)"
    }

    func role(for endpoint: EndpointID) -> String? {
        bindings.first(where: { $0.value.endpoint == endpoint })?.key
    }

    var canEditProfiles: Bool {
        !closed && profileProblem == nil && !isLocked() && !profileBusy() && active.isEmpty &&
        pendingScenes == 0 && !connecting && !ledlyd.lamps.contains { $0.phase == .updating }
    }

    func changeProfile(_ change: EquipmentChange) throws {
        guard canEditProfiles else { throw LightingError(profileProblem ?? "Equipment profiles are locked.") }
        var next = equipment
        try next.change(change)
        try next.save(defaults)
        if next.active != activeProfile { previousScene = nil }
        equipment = next
    }

    func bind(_ role: String?, to endpoint: EndpointID) {
        guard canEditProfiles, endpoints.filter({ $0.id == endpoint }).count == 1,
              role.map(Self.roles.contains) ?? true else { return }
        var next = bindings.filter { $0.value.endpoint != endpoint }
        if let role { next[role] = LightBinding(endpoint: endpoint) }
        saveBindings(next)
    }

    func unbind(_ role: String) {
        guard canEditProfiles else { return }
        saveBindings(bindings.filter { $0.key != role })
    }

    // Keep revocation available during a job. Enabling a role still requires an unlocked profile.
    func canToggleAI(for role: String) -> Bool {
        guard !closed, profileProblem == nil, let binding = bindings[role] else { return false }
        return binding.allowsAI || canEditProfiles
    }

    func allowAI(_ enabled: Bool, for role: String) {
        guard canToggleAI(for: role), bindings[role]?.allowsAI != enabled else { return }
        var next = bindings
        next[role]?.allowsAI = enabled
        saveBindings(next)
    }

    private func saveBindings(_ updated: [String: LightBinding]) {
        guard updated != bindings else { return }
        var next = equipment
        next.active.bindings = updated
        do {
            try next.save(defaults)
            if updated.mapValues(\.endpoint) != bindings.mapValues(\.endpoint) { previousScene = nil }
            equipment = next
        } catch { status = error.localizedDescription }
    }

    func plan(_ changes: [SceneLight], automated: Bool = false) throws -> LightPlan {
        guard !closed, !isLocked() else { throw LightingError("Light controls are locked.") }
        return try ScenePlanner.plan(changes, current: baseline, automated: automated)
    }

    func plan(_ proposals: [ProposedLight], baseline earlier: LightBaseline) throws -> LightPlan {
        guard !closed, !isLocked() else { throw LightingError("Light controls are locked.") }
        return try ScenePlanner.plan(proposals.map(\.request), current: baseline, automated: true, baseline: earlier)
    }

    private func session(_ id: EndpointID) -> (any LightSession)? {
        let owners = sessions.filter { $0.endpoints.contains(where: { $0.id == id }) }
        return owners.count == 1 ? owners[0] : nil
    }

    func apply(_ plan: LightPlan, rememberLights: Bool = true) async -> LightReport {
        pendingScenes += 1
        defer { pendingScenes -= 1 }
        let result = await plan.apply(current: { self.baseline }, locked: { self.isLocked() || self.closed },
                                      sessionFor: session)
        // Named scenes own a combined camera, lighting and look recovery.
        if !result.results.isEmpty { previousScene = rememberLights ? result : nil }
        return result
    }

    var canRestore: Bool {
        guard let previousScene, canEditProfiles,
              let plan = try? previousScene.restorePlan(current: baseline) else { return false }
        return !plan.isEmpty
    }

    func restore() async {
        guard let previousScene, canRestore else { return }
        pendingScenes += 1
        defer { pendingScenes -= 1 }
        do {
            let plan = try previousScene.restorePlan(current: baseline)
            self.previousScene = nil
            let result = await plan.apply(current: { self.baseline }, locked: { self.isLocked() || self.closed },
                                          sessionFor: session)
            status = result.messages.joined(separator: " ")
        } catch { status = error.localizedDescription }
    }

    func edit(_ patch: LightPatch, on endpoint: LightEndpoint) async {
        guard !closed, !isLocked(), let owner = session(endpoint.id),
              active.insert(endpoint.id.device).inserted else {
            status = "Light busy or locked."
            return
        }
        defer { active.remove(endpoint.id.device) }
        do {
            // An unassigned lamp is still available for direct manual control.
            let binding = ["manual": LightBinding(endpoint: endpoint.id)]
            let start = LightBaseline(bindings: binding, endpoints: [endpoint])
            let plan = try ScenePlanner.plan([.init(role: "manual", change: patch)], current: start)
            let report = await plan.apply(current: { .init(bindings: binding, endpoints: self.endpoints) },
                                          locked: { self.isLocked() || self.closed }, sessionFor: { _ in owner })
            status = report.results.first?.receipt.detail ?? ""
        } catch { status = error.localizedDescription }
    }

    func connectWLED(address: String) async {
        guard !closed, !demo, !isLocked(), !connecting else { return }
        connecting = true
        defer { connecting = false }
        do {
            let device = try WLEDController(address: address)
            do { try await device.refresh() } catch {
                device.close()
                throw error
            }
            guard !closed, !Task.isCancelled, let id = device.identity, !wled.contains(where: { $0.identity == id }),
                  !endpoints.contains(where: { $0.id.device == id }) else {
                device.close()
                throw LightingError("WLED is already registered or unavailable.")
            }
            device.changed = { [weak self] in self?.objectWillChange.send() }
            wled.append(device)
            register(device)
            status = "WLED connected. Check the segments before assigning roles."
        } catch { status = (error as? LightingError)?.message ?? "WLED unavailable. Check local network access." }
    }

    func disconnect(_ device: WLEDController) {
        device.close()
        sessions.removeAll { $0 === device }
        wled.removeAll { $0 === device }
    }

    func shutdown() {
        closed = true
        observations.removeAll()
        lampObservations.removeAll()
        sessions.forEach { $0.close() }
        sessions.removeAll()
        previousScene = nil
        wled.removeAll()
    }
}
