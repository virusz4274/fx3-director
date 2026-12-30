import AppKit
import StudioCore

enum AISharingMode: String, CaseIterable {
    case off = "Off", text = "Text only", preview = "Text & preview"
}

private struct AdvisorPreferences: Codable, Equatable {
    struct Choice: Codable, Equatable {
        var modelID: String?
        var efforts = [String: String]()
        var permissions = AIPermissions()
        var scope: String?

        mutating func validateSharing() {
            // Never bind an unscoped saved grant to the next account we discover.
            if (scope ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { scope = nil }
            if scope == nil || !permissions.text { permissions = AIPermissions() }
            if !permissions.stills { permissions.background = false; permissions.scriptImage = false }
        }
    }
    var provider = ""
    var choices = [String: Choice]()
    // Older builds also required a global "watchLight" switch for lighting advice.
    var perProviderAlerts: Bool?
}

/// A job fixes its route before the first await. A new account or binary invalidates sharing consent.
@MainActor final class StudioAdvisor: ObservableObject {
    private static let key = "advisor.preferences.v1"
    let registry: AIProviderRegistry
    let offline: Bool
    private let defaults: UserDefaults
    private var savedPreferences: Data?
    @Published private(set) var preferencesProblem: String?
    @Published private var preferences: AdvisorPreferences
    @Published private(set) var catalog: AIModelCatalog?
    @Published private(set) var loading = false
    @Published private(set) var status: String?
    @Published private(set) var lastAnswer: String?
    @Published private(set) var active = false
    private var generation = UUID(), refreshID = UUID()
    private var frozen: AISelection?
    private var job: AIJob?

    init(offline: Bool = false, registry: AIProviderRegistry = .init(providers: [CodexProvider(), ClaudeProvider()]),
         defaults: UserDefaults = .standard) {
        self.offline = offline
        self.registry = offline ? .init(providers: []) : registry
        self.defaults = defaults
        if !offline, let data = defaults.data(forKey: Self.key),
           var settings = try? JSONDecoder().decode(AdvisorPreferences.self, from: data) {
            let alertsWereOff = settings.perProviderAlerts != true && !defaults.bool(forKey: "watchLight")
            for id in settings.choices.keys {
                settings.choices[id]?.validateSharing()
                if alertsWereOff { settings.choices[id]?.permissions.background = false }
            }
            settings.perProviderAlerts = true
            preferences = settings
            savedPreferences = data
        } else {
            preferences = AdvisorPreferences(perProviderAlerts: true)
            if !offline, defaults.object(forKey: Self.key) != nil {
                preferencesProblem = "Couldn’t read saved AI choices. AI starts off and any new choices last only for this session."
            }
        }
    }

    var providerID: String { preferences.provider }
    var providerName: String { (try? registry.provider(providerID).label) ?? "AI off" }
    private var choice: AdvisorPreferences.Choice { preferences.choices[providerID] ?? .init() }
    var selection: AISelection {
        AISelection(provider: providerID, modelID: choice.modelID, effort: choice.efforts[choice.modelID ?? ""])
    }
    var model: AIModel? { catalog?.models.first { selection.modelID == nil ? $0.isDefault : $0.id == selection.modelID } }
    var permissions: AIPermissions { choice.permissions }
    var sharingMode: AISharingMode {
        permissions.stills ? .preview : (permissions.text ? .text : .off)
    }
    var includeScriptImage: Bool { permissions.scriptImage && permissions.stills }
    var allowsBackground: Bool { !offline && !loading && permissions.allows(.drift, images: 1) }
    private var needsRefresh: Bool {
        guard let catalog else { return true }
        return catalog.fetchedAt.timeIntervalSinceNow < -300
    }

    /// Also used by voice commands and Quick Sets before a local change or countdown.
    func setupIssue(for task: AdvisorTask) -> String? {
        guard !offline else { return nil }
        if providerID.isEmpty { return AIError.disabled.localizedDescription }
        if loading { return "Checking \(providerName). Try again in a moment." }
        if let status, catalog == nil { return status }
        if task == .script {
            return permissions.text ? nil : "In Director, open AI sharing and choose Text only or Text & preview to write scripts."
        }
        return permissions.allows(task, images: 1) ? nil : "In Director, choose Enable direction to share text and preview images with \(providerName)."
    }

    /// A stale window must not re-enable sharing revoked elsewhere, including
    /// during a catalogue refresh. Never silently switch the active job to a new account.
    private func checkPreferences() -> Bool {
        guard !offline, preferencesProblem == nil else { return true }
        let raw = defaults.object(forKey: Self.key)
        if let data = raw as? Data, data == savedPreferences { return true }
        if raw == nil && savedPreferences == nil { return true }
        disableSharing("AI settings changed elsewhere. AI is off here. Reopen the app to load the latest choices. New choices here are temporary.")
        return false
    }

    private func disableSharing(_ message: String) {
        preferencesProblem = message
        preferences = AdvisorPreferences(perProviderAlerts: true)
        catalog = nil
        job = nil
    }

    private func save() {
        guard !offline, preferencesProblem == nil, checkPreferences() else { return }
        // A catalogue refresh with no changes should not invalidate other windows.
        if let savedPreferences,
           (try? JSONDecoder().decode(AdvisorPreferences.self, from: savedPreferences)) == preferences { return }
        if let data = try? JSONEncoder().encode(preferences) {
            defaults.set(data, forKey: Self.key)
            if defaults.data(forKey: Self.key) == data {
                savedPreferences = data
                return
            }
        }
        disableSharing("Couldn’t save AI settings. AI is off here. New choices are temporary. Check sharing permissions after reopening because previous choices may return.")
    }

    func select(provider id: String) {
        guard !active, !offline, id.isEmpty || (try? registry.provider(id)) != nil else { return }
        refreshID = UUID()
        catalog = nil
        loading = false
        status = nil
        lastAnswer = nil
        preferences.provider = id
        save()
    }

    func select(model id: String?) {
        guard !active, id == nil || catalog?.models.contains(where: { $0.id == id }) == true else { return }
        preferences.choices[providerID, default: .init()].modelID = id
        status = nil
        save()
    }

    func select(effort: String?) {
        guard !active else { return }
        if let effort, model?.efforts.contains(effort) != true { return }
        preferences.choices[providerID, default: .init()].efforts[choice.modelID ?? ""] = effort
        status = nil
        save()
    }

    /// Only a deliberate choice of a new provider gets the direction defaults.
    /// A refresh, a restored provider or an account change never expands access.
    func connect(to id: String) async {
        guard !active, !offline, !id.isEmpty, (try? registry.provider(id)) != nil else { return }
        select(provider: id)
        guard providerID == id else { return }
        await refresh(firstSelection: true)
    }

    func refresh() async {
        await refresh(firstSelection: false)
    }

    private func refresh(firstSelection: Bool) async {
        guard !active, !offline else { return }
        do { try await reload(firstSelection: firstSelection) }
        catch is CancellationError {}
        catch { status = message(for: error as? AIError ?? .catalog) }
    }

    private func message(for issue: AIError) -> String {
        switch issue {
        case .signedOut: return "Sign in to \(providerName) on this Mac, then try again."
        case .missing: return "Couldn’t find \(providerName) on this Mac. Check its installation and try again."
        default: return issue.localizedDescription
        }
    }

    private func reload(firstSelection: Bool = false) async throws {
        let provider = try registry.provider(providerID)
        let request = UUID()
        refreshID = request
        loading = true
        status = nil
        defer { if request == refreshID { loading = false } }
        let fresh: AIModelCatalog
        do { fresh = try await provider.discover() }
        catch {
            guard request == refreshID else { throw CancellationError() }
            catalog = nil
            throw error
        }
        try Task.checkCancellation()
        guard request == refreshID, providerID == fresh.provider else { throw CancellationError() }
        guard !fresh.scope.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            catalog = nil
            throw AIError.catalog
        }
        let changed = choice.scope != nil && choice.scope != fresh.scope
        var next = choice
        if changed {
            next.permissions = AIPermissions()
        } else if firstSelection, preferences.choices[providerID] == nil, preferencesProblem == nil, !active {
            next.permissions.text = true
            next.permissions.stills = true
        }
        next.scope = fresh.scope
        preferences.choices[providerID] = next
        catalog = fresh
        save()
        guard !changed else { throw AIError.accountChanged }
    }

    /// A single action can enable text and preview. Recheck a restored account
    /// before adding access, but let people reduce sharing without a connection.
    private func verifyForGrant() async -> Bool {
        guard !active, !offline, !loading, !providerID.isEmpty, checkPreferences() else { return false }
        let original = permissions
        do {
            if needsRefresh { try await reload() }
            guard !active, !loading, permissions == original, let catalog, catalog.provider == providerID,
                  catalog.scope == choice.scope else { return false }
            return checkPreferences()
        } catch is CancellationError { return false }
        catch { status = message(for: error as? AIError ?? .catalog); return false }
    }

    func setSharing(_ mode: AISharingMode) async {
        guard !active, !offline, !providerID.isEmpty, mode != sharingMode, checkPreferences() else { return }
        if mode == .preview || sharingMode == .off {
            guard await verifyForGrant() else { return }
        }
        var next = choice
        next.permissions.text = mode != .off
        next.permissions.stills = mode == .preview
        next.validateSharing()
        preferences.choices[providerID] = next
        if catalog != nil { status = nil }
        save()
    }

    func setExtra(_ key: WritableKeyPath<AIPermissions, Bool>, enabled: Bool) async {
        guard !active, !offline, key == \.scriptImage || key == \.background,
              sharingMode == .preview, permissions[keyPath: key] != enabled, checkPreferences() else { return }
        if enabled { guard await verifyForGrant() else { return } }
        preferences.choices[providerID]?.permissions[keyPath: key] = enabled
        save()
    }

    func beginJob() {
        generation = UUID()
        frozen = selection
        job = nil
        active = true
    }

    func endJob() {
        generation = UUID()
        frozen = nil
        job = nil
        active = false
    }

    func ask<T: Decodable>(_ type: T.Type, task: AdvisorTask, system: String, text: String,
                           images: [CGImage], schema: String) async throws -> T {
        try Task.checkCancellation()
        let transient = !active
        if transient { beginJob() }
        let token = generation
        defer { if transient && generation == token { endJob() } }
        guard task.images.contains(images.count), task != .script || !includeScriptImage || !images.isEmpty else {
            throw AIError.unsupported
        }
        if offline {
            return try AdvisorOutput.decode(type, data: AdvisorOutput.demo(task, text: text), schema: schema)
        }
        guard checkPreferences() else { throw AIError.permission }
        guard let route = frozen else { throw AIError.disabled }
        let provider = try registry.provider(route.provider)
        guard !loading else { throw AIError.checking }
        guard permissions.allows(task, images: images.count) else { throw AIError.permission }
        do {
            if job == nil {
                if needsRefresh { try await reload() }
                guard token == generation, let catalog else { throw CancellationError() }
                job = try AIJob(selection: route, catalog: catalog)
            }
            guard var pinned = job else { throw AIError.catalog }
            try pinned.check(task, images: images.count, permissions: permissions)
            let bytes = try images.map { image -> Data in
                guard let jpeg = StudioJPEG.encode(image) else { throw AIError.unsupported }
                return jpeg
            }
            let query = AIQuery(job: pinned, task: task, system: system, text: text, images: bytes, schema: schema)
            let reply = try await provider.answer(query)
            try Task.checkCancellation()
            guard token == generation else { throw CancellationError() }
            guard checkPreferences() else { throw AIError.permission }
            lastAnswer = "\(provider.label) · requested \(pinned.model.invocation ?? "default") · reported \(reply.model ?? "unknown")" +
                (reply.tokens.map { " · \($0) tokens" } ?? "")
            try pinned.accept(reported: reply.model)
            job = pinned
            status = nil
            return try AdvisorOutput.decode(type, data: reply.answer, schema: schema)
        } catch is CancellationError { throw CancellationError() }
        catch {
            guard token == generation else { throw CancellationError() }
            let issue = error as? AIError ?? .request
            if [.request, .rerouted, .signedOut, .missing].contains(issue) || (issue == .retired && job != nil) {
                catalog = nil
            }
            if issue == .accountChanged, let job, choice.scope == job.scope {
                catalog = nil
                preferences.choices[providerID]?.permissions = AIPermissions()
                save()
            }
            status = message(for: issue)
            throw issue
        }
    }
}
