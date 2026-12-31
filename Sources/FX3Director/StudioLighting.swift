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
    /// The stored selection, camera pin and light permissions form one setup.
    /// Recheck it when using a profile, including after asynchronous work.
    var profileFreshnessProblem: String? {
        guard let defaults else { return nil }
        if let profileProblem { return profileProblem }
        guard defaults.lightingMatches(EquipmentProfiles.key, expected: equipment) else {
            return EquipmentProfiles.changedMessage
        }
        return nil
    }
    var activeProfile: EquipmentProfile { equipment.active }
    var profiles: [EquipmentProfile] { equipment.all }
    var bindings: [String: LightBinding] { activeProfile.bindings }
    @Published private(set) var wled: [WLEDController] = []
    @Published private(set) var savedWLED: [SavedWLED] = []
    @Published private(set) var wledStorageProblem: String?
    private var temporaryWLEDOnly = false
    var canConnectWLED: Bool { wledStorageProblem == nil || temporaryWLEDOnly }
    private let makeWLED: @MainActor (String) throws -> WLEDController
    var offlineWLED: [SavedWLED] {
        savedWLED.filter { item in !wled.contains { $0.identity == item.id } }
    }
    @Published var status = ""
    @Published private(set) var connecting = false
    @Published var reconnectingSavedLights = false
    @Published private var previousScene: LightReport?
    private var sessions: [any LightSession] = []
    private var observations = Set<AnyCancellable>()
    private let defaults: UserDefaults?
    private var closed = false
    @Published private var active = Set<DeviceID>()
    @Published private var pendingScenes = 0
    static let roles = ["key", "fill", "background", "rim", "hair", "accent", "practical", "ambient"]

    init(amaran: Amaran, makeLEDLYD: @escaping @MainActor () -> LEDLYDTransport = { LEDLYDBluetooth() },
         demo: Bool, defaults: UserDefaults? = .standard,
         makeWLED: @escaping @MainActor (String) throws -> WLEDController = { try WLEDController(address: $0) }) {
        self.amaran = amaran
        self.demo = demo
        self.makeWLED = makeWLED
        self.defaults = demo ? nil : defaults
        ledlyd = LEDLYDRig(defaults: self.defaults) {
            LEDLYDController(makeTransport: {
                if demo { return DemoLEDLYD() }
                return makeLEDLYD()
            }, defaults: demo ? nil : defaults)
        }
        do { savedWLED = try SavedWLED.load(self.defaults) }
        catch {
            // No cached addresses to reuse. Explicitly typed addresses can still be tried.
            temporaryWLEDOnly = true
            wledStorageProblem = "Couldn’t read saved WLED controllers. The list is unchanged. New connections are temporary."
        }
        do { equipment = try EquipmentProfiles.load(self.defaults) }
        catch {
            profileProblem = (error as? LightingError)?.message ?? "Could not read equipment profiles. The saved data was left unchanged."
            status = profileProblem ?? ""
        }
        register(ledlyd)
        ledlyd.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &observations)
        ledlyd.library?.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &observations)
        if !demo {
            register(amaran)
            amaran.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &observations)
        }
        ledlyd.$lamps.sink { [weak self] lamps in
            for lamp in lamps {
                lamp.isLocked = { [weak self] in self?.isLocked() ?? true }
            }
        }.store(in: &observations)
    }

    func register(_ session: any LightSession) {
        guard !closed, !sessions.contains(where: { $0 === session }) else { return }
        sessions.append(session)
        objectWillChange.send()
    }

    var endpoints: [LightEndpoint] { sessions.flatMap(\.endpoints) }
    var baseline: LightBaseline {
        // Do not address hardware using roles or permissions superseded in another window.
        .init(bindings: profileFreshnessProblem == nil ? bindings : [:], endpoints: endpoints)
    }
    func snapshot() -> [SceneLight] { baseline.snapshot() }

    func name(for endpoint: LightEndpoint) -> String {
        if let lamp = ledlyd.lamps.first(where: { $0.endpoint?.id == endpoint.id }) {
            return lampName(lamp)
        }
        let hint = String(endpoint.id.device.rawValue.suffix(4))
        return "\(endpoint.name) · \(hint)"
    }

    func lampName(_ lamp: LEDLYDController) -> String {
        guard let device = lamp.device else { return "LEDLYD" }
        let name = ledlyd.library?.name(for: device) ?? device.name
        let suffix = " · \(device.id.uuidString.suffix(4))"
        return demo || name.contains(suffix) ? name : name + suffix
    }

    // Offline labels describe the saved assignment without supplying a live reading.
    func savedLampID(_ lamp: LEDLYDController) -> EndpointID? {
        guard ledlyd.isSaved(lamp), let device = lamp.device else { return nil }
        return EndpointID(device: DeviceID("ledlyd.\(device.id.uuidString)"))
    }

    func offlineName(for id: EndpointID) -> String? {
        if let lamp = ledlyd.lamps.first(where: { $0.reading == nil && savedLampID($0) == id }) {
            return lampName(lamp)
        }
        guard let item = offlineWLED.first(where: { $0.id == id.device }) else { return nil }
        let channel = id.channel.split(separator: ".")
        if channel.count == 4, channel[0] == "seg", let segment = Int(channel[1]) {
            return "\(item.label) · Segment \(segment)"
        }
        return id.channel == "main" ? "\(item.label) · Master" : nil
    }

    func role(for endpoint: EndpointID) -> String? {
        bindings.first(where: { $0.value.endpoint == endpoint })?.key
    }

    var canEditProfiles: Bool {
        !closed && profileFreshnessProblem == nil && !isLocked() && !profileBusy() && active.isEmpty &&
        pendingScenes == 0 && !connecting && !ledlyd.lamps.contains { $0.phase == .updating }
    }

    var manualEditInProgress: Bool {
        !active.isEmpty || connecting || reconnectingSavedLights ||
        ledlyd.lamps.contains { $0.phase == .updating && $0.sceneAllowed == nil }
    }

    func changeProfile(_ change: EquipmentChange) throws {
        guard canEditProfiles else { throw LightingError(profileFreshnessProblem ?? "Equipment profiles are locked.") }
        var next = equipment
        try next.change(change)
        try next.save(defaults, replacing: equipment)
        if next.active != activeProfile { previousScene = nil }
        equipment = next
    }

    func bind(_ role: String?, to endpoint: EndpointID) {
        guard canEditProfiles, endpoints.filter({ $0.id == endpoint }).count == 1,
              role.map(Self.roles.contains) ?? true else { return }
        var next = bindings.filter { $0.value.endpoint != endpoint }
        if let role { next[role] = LightBinding(endpoint: endpoint, allowsAI: activeProfile.allowsAI(for: endpoint)) }
        saveBindings(next)
    }

    func unbind(_ role: String) {
        guard canEditProfiles else { return }
        saveBindings(bindings.filter { $0.key != role })
    }

    /// Save a new role only together with the scene that needs it. No device commands.
    func withAssignments<T>(_ additions: [String: LightEndpoint], captured: EquipmentProfile?,
                            save: () throws -> T) throws -> T {
        guard let captured else { return try save() }
        guard canEditProfiles, captured == activeProfile else {
            throw LightingError(profileFreshnessProblem ?? "The setup changed. Close this draft and capture it again.")
        }
        guard !additions.isEmpty else { return try save() }
        var updated = bindings
        for (role, lamp) in additions {
            guard updated[role] == nil, !updated.values.contains(where: { $0.endpoint == lamp.id }),
                  endpoints.filter({ $0.id == lamp.id }) == [lamp] else {
                throw LightingError("A light changed. Capture the setup again or uncheck that light.")
            }
            updated[role] = LightBinding(endpoint: lamp.id, allowsAI: captured.allowsAI(for: lamp.id))
        }
        var next = equipment
        next.active.replaceBindings(updated)
        try next.save(defaults, replacing: equipment)
        do {
            let result = try save()
            equipment = next
            previousScene = nil
            return result
        } catch let uncertain as StudioStorage.ArchiveFile.WriteMayHaveChanged {
            // The scene may already reference these assignments. Rolling them
            // back could silently retarget or disconnect its saved roles.
            equipment = next
            previousScene = nil
            let warning = "The scene save could not be verified and may have changed. New light assignments were not rolled back. Reopen FX3 Director and check the scene and light assignments."
            profileProblem = warning
            status = warning
            throw uncertain
        } catch let saveError {
            do { try equipment.save(defaults, replacing: next) }
            catch {
                var warning = "The scene could not be saved. Reopen the app to check light assignments."
                if let cleanup = saveError as? StudioStorage.ArchiveFile.CandidateCleanupFailed {
                    warning += " " + cleanup.localizedDescription
                }
                profileProblem = warning
                throw LightingError(warning)
            }
            throw saveError
        }
    }

    // Keep revocation available during a job. Enabling requires an unlocked profile.
    func cameraAIEnabled(_ sourceID: String) -> Bool {
        profileFreshnessProblem == nil && activeProfile.excludedCameras?.contains(sourceID) != true
    }

    func canToggleCameraAI(_ sourceID: String) -> Bool {
        !closed && (cameraAIEnabled(sourceID) || canEditProfiles)
    }

    func setCameraAI(_ enabled: Bool, sourceID: String) {
        guard canToggleCameraAI(sourceID), cameraAIEnabled(sourceID) != enabled else { return }
        var next = equipment
        var excluded = activeProfile.excludedCameras ?? []
        if enabled { excluded.remove(sourceID) } else { excluded.insert(sourceID) }
        next.active.excludedCameras = excluded.isEmpty ? nil : excluded
        saveProfile(next, revoking: !enabled)
    }

    func canToggleAI(for id: EndpointID) -> Bool {
        !closed && (activeProfile.allowsAI(for: id) || canEditProfiles)
    }

    func allowAI(_ enabled: Bool, for id: EndpointID) {
        guard canToggleAI(for: id), activeProfile.allowsAI(for: id) != enabled,
              endpoints.filter({ $0.id == id }).count == 1 else { return }
        if let role = role(for: id) {
            allowAI(enabled, for: role)
            return
        }
        var next = equipment
        var excluded = activeProfile.excludedUnassignedLights ?? []
        if enabled { excluded.remove(id) } else { excluded.insert(id) }
        next.active.excludedUnassignedLights = excluded.isEmpty ? nil : excluded
        saveProfile(next, revoking: !enabled)
    }

    func canToggleAI(for role: String) -> Bool {
        guard !closed, let binding = bindings[role] else { return false }
        return binding.allowsAI || canEditProfiles
    }

    func allowAI(_ enabled: Bool, for role: String) {
        guard canToggleAI(for: role), bindings[role]?.allowsAI != enabled else { return }
        var next = bindings
        next[role]?.allowsAI = enabled
        saveBindings(next, revoking: !enabled)
    }

    private func saveBindings(_ updated: [String: LightBinding], revoking: Bool = false) {
        guard updated != bindings else { return }
        var next = equipment
        next.active.replaceBindings(updated)
        saveProfile(next, revoking: revoking)
    }

    private func saveProfile(_ next: EquipmentProfiles, revoking: Bool) {
        do {
            try next.save(defaults, replacing: equipment)
            if next.active.bindings.mapValues(\.endpoint) != bindings.mapValues(\.endpoint) { previousScene = nil }
            equipment = next
        } catch {
            // A failed save must never leave a revoked permission active here.
            if revoking { equipment = next }
            status = error.localizedDescription
            if revoking { status += " AI permission was turned off locally. Check it again after reopening." }
            profileProblem = status
        }
    }

    func plan(_ changes: [SceneLight], automated: Bool = false) throws -> LightPlan {
        guard !closed, !isLocked() else { throw LightingError("Light controls are locked.") }
        if let problem = profileFreshnessProblem { throw LightingError(problem) }
        return try ScenePlanner.plan(changes, current: automated ? aiBaseline : baseline, automated: automated)
    }

    func plan(_ proposals: [ProposedLight], baseline earlier: LightBaseline) throws -> LightPlan {
        guard !closed, !isLocked() else { throw LightingError("Light controls are locked.") }
        if let problem = profileFreshnessProblem { throw LightingError(problem) }
        return try ScenePlanner.plan(proposals.map(\.request), current: aiBaseline, automated: true, baseline: earlier)
    }

    private func session(_ id: EndpointID) -> (any LightSession)? {
        let owners = sessions.filter { $0.endpoints.contains(where: { $0.id == id }) }
        return owners.count == 1 ? owners[0] : nil
    }

    func apply(_ plan: LightPlan, rememberLights: Bool = true,
               permitted: @escaping @MainActor () -> Bool = { true }) async -> LightReport {
        pendingScenes += 1
        defer { pendingScenes -= 1 }
        let result = await plan.apply(current: { self.aiBaseline }, locked: { self.isLocked() || self.closed || !permitted() },
                                      sessionFor: session)
        // Named scenes own a combined camera, lighting and look recovery.
        if !result.isUnchanged { previousScene = rememberLights ? result : nil }
        return result
    }

    var canRestore: Bool {
        guard let previousScene, canEditProfiles,
              let plan = try? previousScene.restorePlan(current: aiBaseline) else { return false }
        return !plan.isEmpty
    }

    func restore() async {
        guard let previousScene, canRestore else { return }
        pendingScenes += 1
        defer { pendingScenes -= 1 }
        do {
            let plan = try previousScene.restorePlan(current: aiBaseline)
            self.previousScene = nil
            let result = await plan.apply(current: { self.aiBaseline }, locked: { self.isLocked() || self.closed },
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

    private func currentWLEDList() -> Bool {
        guard let defaults, !temporaryWLEDOnly else { return true }
        guard canConnectWLED else { return false }
        guard defaults.lightingMatches(SavedWLED.key, expected: savedWLED, missing: []) else {
            status = "Saved WLED controllers changed elsewhere. Reopen the app to load the latest addresses."
            wledStorageProblem = status
            return false
        }
        return true
    }

    private func storeWLED(_ items: [SavedWLED]) {
        guard let defaults, wledStorageProblem == nil, items != savedWLED else { return }
        guard let data = try? JSONEncoder().encode(items) else {
            wledStorageProblem = "Couldn’t save WLED controllers. The previous list is unchanged."
            return
        }
        defaults.set(data, forKey: SavedWLED.key)
        guard defaults.data(forKey: SavedWLED.key) == data else {
            wledStorageProblem = "Couldn’t verify the saved WLED controllers. Reopen the app to check the addresses."
            return
        }
        savedWLED = items
    }

    func removeWLED(_ item: SavedWLED) {
        guard !closed, !isLocked(), !connecting, offlineWLED.contains(item), currentWLEDList() else { return }
        storeWLED(savedWLED.filter { $0.id != item.id })
        if !savedWLED.contains(item) { status = "Removed the saved WLED controller." }
    }

    func reconnectWLED(_ item: SavedWLED) async {
        guard offlineWLED.contains(item) else { return }
        await connectWLED(address: item.address)
    }

    func connectWLED(address: String) async {
        guard !closed, !demo, !isLocked(), !connecting, currentWLEDList() else { return }
        connecting = true
        defer { connecting = false }
        do {
            // A typed address and the Reconnect button get the same identity check.
            let expected = savedWLED.first { $0.address == address }
            let device = try makeWLED(address)
            do { try await device.refresh() } catch {
                device.close()
                throw error
            }
            guard currentWLEDList() else { device.close(); return }
            guard !closed, !isLocked(), !Task.isCancelled, let id = device.identity, !wled.contains(where: { $0.identity == id }),
                  !endpoints.contains(where: { $0.id.device == id }) else {
                device.close()
                throw LightingError("WLED is already registered or unavailable.")
            }
            if let expected, expected.id != id {
                device.close()
                throw LightingError("A different WLED controller answered. Check the address or remove the saved entry before connecting a replacement.")
            }
            var updated = savedWLED
            let item = SavedWLED(id: id, address: address)
            if let index = updated.firstIndex(where: { $0.id == id }) { updated[index] = item }
            else { updated.append(item) }
            storeWLED(updated)
            device.changed = { [weak self, weak device] in
                guard let self, let device, !self.closed else { return }
                // Loss of a verified reading ends this session. The saved row
                // immediately offers a fresh, identity-checked connection.
                if device.endpoints.isEmpty, self.savedWLED.contains(item) {
                    self.disconnect(device)
                } else {
                    self.objectWillChange.send()
                }
            }
            wled.append(device)
            register(device)
            status = "WLED connected. Check the segments before assigning roles."
        } catch { status = (error as? LightingError)?.message ?? "WLED unavailable. Check local network access." }
    }

    func disconnect(_ device: WLEDController) {
        device.changed = nil
        device.close()
        sessions.removeAll { $0 === device }
        wled.removeAll { $0 === device }
        status = "WLED disconnected."
    }

    func shutdown() {
        closed = true
        observations.removeAll()
        sessions.forEach { $0.close() }
        sessions.removeAll()
        previousScene = nil
        wled.removeAll()
    }
}
