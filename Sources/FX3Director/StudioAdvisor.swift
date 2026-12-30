import AppKit
import StudioCore

private struct AdvisorPreferences: Codable {
    struct Choice: Codable {
        var modelID: String?
        var efforts = [String: String]()
        var permissions = AIPermissions()
        var scope: String?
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
    private(set) var preferencesProblem: String?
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
           let settings = try? JSONDecoder().decode(AdvisorPreferences.self, from: data) {
            preferences = settings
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

    private func save() {
        if !offline, preferencesProblem == nil, let data = try? JSONEncoder().encode(preferences) {
            defaults.set(data, forKey: Self.key)
        }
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

    func permit(_ key: WritableKeyPath<AIPermissions, Bool>, _ enabled: Bool) {
        guard !active, catalog != nil else { return }
        var options = choice.permissions
        options[keyPath: key] = enabled
        if !options.text { options = AIPermissions() }
        if !options.stills { options.background = false; options.scriptImage = false }
        preferences.choices[providerID, default: .init()].permissions = options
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
            status = issue.localizedDescription
            throw issue
        }
    }
}
