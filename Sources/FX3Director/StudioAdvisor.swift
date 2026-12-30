import AppKit
import StudioCore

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
            for id in settings.choices.keys { settings.choices[id]?.validateSharing() }
            preferences = settings
            savedPreferences = data
        } else {
            preferences = AdvisorPreferences()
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
    var includeScriptImage: Bool { permissions.scriptImage && permissions.stills }
    var allowsBackground: Bool { !offline && permissions.allows(.drift, images: 1) }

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
        preferences = AdvisorPreferences()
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

    func canChangePermission(_ key: WritableKeyPath<AIPermissions, Bool>) -> Bool {
        guard !active, !offline, !providerID.isEmpty else { return false }
        if permissions[keyPath: key] { return true } // Revocation never needs a provider connection.
        guard !loading, let catalog, catalog.scope == choice.scope else { return false }
        if key == \AIPermissions.text { return true }
        if key == \AIPermissions.stills { return permissions.text }
        return permissions.stills
    }

    func permit(_ key: WritableKeyPath<AIPermissions, Bool>, _ enabled: Bool) {
        guard permissions[keyPath: key] != enabled, canChangePermission(key) else { return }
        var next = choice
        next.permissions[keyPath: key] = enabled
        next.validateSharing()
        preferences.choices[providerID] = next
        save()
    }

    func refresh() async {
        guard !active, !offline else { return }
        do { try await reload() }
        catch is CancellationError {}
        catch { status = (error as? AIError ?? .catalog).localizedDescription }
    }

    private func reload() async throws {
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
        if changed { next.permissions = AIPermissions() }
        next.scope = fresh.scope
        preferences.choices[providerID] = next
        catalog = fresh
        save()
        guard !changed else { throw AIError.accountChanged }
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
        guard permissions.allows(task, images: images.count) else { throw AIError.permission }
        if job == nil {
            if loading || catalog == nil || (catalog?.fetchedAt.timeIntervalSinceNow ?? 0) < -300 { try await reload() }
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
        do {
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
            if [.retired, .request, .rerouted, .accountChanged, .signedOut, .missing].contains(issue) { catalog = nil }
            if issue == .accountChanged, choice.scope == pinned.scope {
                preferences.choices[providerID]?.permissions = AIPermissions()
                save()
            }
            status = issue.localizedDescription
            throw issue
        }
    }
}
