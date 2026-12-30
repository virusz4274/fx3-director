import Foundation
import StudioCore
import Testing
@testable import FX3Director

private actor ControlledProvider: AIProvider {
    nonisolated let id: String
    nonisolated let label = "Shared name"
    private(set) var calls = [AIQuery]()
    private(set) var refreshes = 0
    private var account = "original"
    private var pause = false
    private var release: CheckedContinuation<Void, Never>?
    init(_ id: String) { self.id = id }
    func changeAccount(to value: String = "other account") { account = value }
    func pauseNext() { pause = true }
    func resume() { release?.resume(); release = nil }
    func isWaiting() -> Bool { release != nil }

    private func waitIfNeeded() async {
        guard pause else { return }
        pause = false
        await withCheckedContinuation { release = $0 }
    }

    func discover() async throws -> AIModelCatalog {
        refreshes += 1
        let model = AIModel(id: "id", invocation: "alias", label: "Shared model", isDefault: true,
                            efforts: ["new"], imageLimit: 3)
        let catalog = try AIModelCatalog(provider: id, scope: account, models: [model])
        await waitIfNeeded()
        return catalog
    }

    func answer(_ query: AIQuery) async throws -> AIReply {
        guard query.job.scope == account else { throw AIError.accountChanged }
        calls.append(query)
        await waitIfNeeded()
        return AIReply(answer: Data(#"{"answer":"accepted"}"#.utf8), model: "resolved", tokens: 10)
    }
}

private struct DemoAnswer: Decodable {
    let answer: String
    @MainActor static func get(_ advisor: StudioAdvisor) async throws -> String {
        try await advisor.ask(Self.self, task: .script, system: "system", text: "sample", images: [],
                              schema: #"{"type":"object","required":["answer"],"properties":{"answer":{"type":"string"}}}"#).answer
    }
}

@Test @MainActor func firstProviderChoiceEnablesDirectionWithoutSendingAnything() async throws {
    let suite = UUID().uuidString
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let first = ControlledProvider("first"), second = ControlledProvider("second")
    let registry = AIProviderRegistry(providers: [first, second])
    let advisor = StudioAdvisor(registry: registry, defaults: prefs)
    #expect(advisor.providerID.isEmpty && advisor.sharingMode == .off)
    #expect(advisor.setupIssue(for: .direction) != nil)
    await advisor.connect(to: first.id)
    #expect(advisor.sharingMode == .preview && advisor.setupIssue(for: .direction) == nil)
    #expect(advisor.permissions.allows(.look, images: 1) && advisor.permissions.allows(.review, images: 3))
    #expect(!advisor.includeScriptImage && !advisor.allowsBackground)
    #expect(await first.calls.isEmpty)
    await advisor.setExtra(\.scriptImage, enabled: true)
    await advisor.setExtra(\.background, enabled: true)
    #expect(advisor.includeScriptImage && advisor.allowsBackground)
    await advisor.setSharing(.text)
    #expect(advisor.setupIssue(for: .script) == nil && advisor.setupIssue(for: .look) != nil)
    #expect(!advisor.includeScriptImage && !advisor.allowsBackground)
    await advisor.connect(to: second.id)
    #expect(advisor.sharingMode == .preview && !advisor.allowsBackground)
    await advisor.setSharing(.off)
    advisor.select(provider: "")
    let restored = StudioAdvisor(registry: registry, defaults: prefs)
    await restored.connect(to: first.id)
    #expect(restored.sharingMode == .text)
    await restored.connect(to: second.id)
    #expect(restored.sharingMode == .off)
    let reopened = StudioAdvisor(registry: registry, defaults: prefs)
    #expect(reopened.catalog == nil)
    await reopened.setSharing(.preview)
    #expect(reopened.sharingMode == .preview && !reopened.includeScriptImage && !reopened.allowsBackground)
    #expect(await second.calls.isEmpty)
    #expect(try await DemoAnswer.get(reopened) == "accepted")
}

@Test @MainActor func lateOrFailedProviderChecksNeverEnableSharing() async throws {
    let suite = UUID().uuidString
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let provider = ControlledProvider("fixture")
    let registry = AIProviderRegistry(providers: [provider])
    let advisor = StudioAdvisor(registry: registry, defaults: prefs)
    await provider.pauseNext()
    let pending = Task { await advisor.connect(to: provider.id) }
    while !(await provider.isWaiting()) { await Task.yield() }
    #expect(advisor.loading && advisor.setupIssue(for: .direction) != nil && advisor.sharingMode == .off)
    await #expect(throws: AIError.checking) { try await DemoAnswer.get(advisor) }
    advisor.select(provider: "")
    await provider.resume()
    await pending.value
    #expect(advisor.providerID.isEmpty && advisor.catalog == nil && advisor.sharingMode == .off)
    await provider.changeAccount(to: " ")
    await advisor.connect(to: provider.id)
    #expect(advisor.sharingMode == .off && advisor.status != nil)
    await provider.changeAccount(to: "original")
    await advisor.connect(to: provider.id)
    #expect(advisor.sharingMode == .preview)
    await provider.changeAccount()
    await advisor.connect(to: provider.id)
    #expect(advisor.sharingMode == .off && advisor.status == AIError.accountChanged.localizedDescription)
    await advisor.connect(to: provider.id)
    #expect(advisor.sharingMode == .off)
    await provider.changeAccount(to: "third")
    let restored = StudioAdvisor(registry: registry, defaults: prefs)
    await restored.setSharing(.preview)
    #expect(restored.sharingMode == .off && restored.status != nil)
    #expect(await provider.calls.isEmpty)
}

@Test(arguments: [true, false])
@MainActor func oldLightingAlertsRequireBothPreviousSwitches(enabled: Bool) async throws {
    let suite = UUID().uuidString
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let first = ControlledProvider("first"), second = ControlledProvider("second")
    let registry = AIProviderRegistry(providers: [first, second])
    let choice: [String: Any] = ["scope": "original", "efforts": [:] as [String: String],
        "permissions": ["text": true, "stills": true, "background": true, "scriptImage": false]]
    let settings: [String: Any] = ["provider": first.id, "choices": [first.id: choice, second.id: choice]]
    prefs.set(try JSONSerialization.data(withJSONObject: settings), forKey: "advisor.preferences.v1")
    prefs.set(enabled, forKey: "watchLight")
    let advisor = StudioAdvisor(registry: registry, defaults: prefs)
    #expect(advisor.allowsBackground == enabled)
    await advisor.setExtra(\.background, enabled: !enabled)
    #expect(advisor.allowsBackground != enabled)
    let restored = StudioAdvisor(registry: registry, defaults: prefs)
    #expect(restored.allowsBackground != enabled)
    await restored.connect(to: second.id)
    #expect(restored.allowsBackground == enabled)
    #expect(await first.calls.isEmpty)
}

@Test @MainActor func consentAndChoicesAreScopedAndJobsStayPinned() async throws {
    let suite = UUID().uuidString
    let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    let first = ControlledProvider("first"), second = ControlledProvider("second")
    let registry = AIProviderRegistry(providers: [first, second])
    let advisor = StudioAdvisor(registry: registry, defaults: prefs)
    await #expect(throws: AIError.disabled) { try await DemoAnswer.get(advisor) }
    advisor.select(provider: first.id)
    await advisor.refresh()
    advisor.select(model: "id")
    advisor.select(effort: "new")
    await advisor.setSharing(.text)
    advisor.beginJob()
    let one = try await DemoAnswer.get(advisor)
    advisor.select(provider: second.id)
    advisor.select(effort: nil)
    let two = try await DemoAnswer.get(advisor)
    advisor.endJob()
    #expect(one == "accepted" && two == one)
    let sent = await first.calls
    #expect(sent.count == 2 && sent.last?.job.reportedModel == "resolved")
    #expect(sent.first?.job.selection.effort == "new" && sent.last?.job.selection.effort == "new")
    #expect(await second.calls.isEmpty)
    advisor.select(provider: second.id)
    await advisor.refresh()
    #expect(advisor.selection.modelID == nil && !advisor.permissions.text)
    await #expect(throws: AIError.permission) { try await DemoAnswer.get(advisor) }
    let restored = StudioAdvisor(registry: registry, defaults: prefs)
    restored.select(provider: first.id)
    await restored.refresh()
    #expect(restored.selection.effort == "new" && restored.permissions.text)
    await first.changeAccount()
    await restored.refresh()
    #expect(!restored.permissions.text)
    await #expect(throws: AIError.permission) { try await DemoAnswer.get(restored) }
    #expect(await first.calls.count == 2)
}

private final class AdvisorTestPreferences: UserDefaults {
    var reject = false
    var attempts = 0
    override func set(_ value: Any?, forKey key: String) {
        if key == "advisor.preferences.v1" {
            attempts += 1
            if reject { return }
        }
        super.set(value, forKey: key)
    }
}

@Test @MainActor func failedAIRevocationWarnsImmediatelyAndDisablesSharingLocally() async throws {
    let suite = UUID().uuidString
    let prefs = try #require(AdvisorTestPreferences(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let provider = ControlledProvider("fixture")
    let registry = AIProviderRegistry(providers: [provider])
    let advisor = StudioAdvisor(registry: registry, defaults: prefs)
    await advisor.connect(to: provider.id)
    await advisor.setExtra(\.background, enabled: true)
    let count = prefs.attempts
    await advisor.refresh()
    #expect(prefs.attempts == count)
    prefs.reject = true
    await advisor.setSharing(.off)
    #expect(advisor.preferencesProblem != nil && advisor.providerID.isEmpty)
    #expect(advisor.permissions == AIPermissions() && !advisor.allowsBackground)
    await #expect(throws: AIError.disabled) { try await DemoAnswer.get(advisor) }
    #expect(await provider.calls.isEmpty)
    // The rejected write left the old permissions in storage. The warning must
    // appear before quitting, even if the user makes no further requests.
    #expect(StudioAdvisor(registry: registry, defaults: prefs).permissions.text)
}

@Test @MainActor func restoredSharingCanBeRevokedBeforeFirstRefresh() async throws {
    let suite = UUID().uuidString
    let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    let first = ControlledProvider("first")
    let registry = AIProviderRegistry(providers: [first])
    let advisor = StudioAdvisor(registry: registry, defaults: prefs)
    await advisor.connect(to: first.id)
    advisor.select(model: "id")
    advisor.select(effort: "new")
    await advisor.setExtra(\.background, enabled: true)
    await advisor.setExtra(\.scriptImage, enabled: true)

    let restored = StudioAdvisor(registry: registry, defaults: prefs)
    #expect(restored.catalog == nil && restored.selection == advisor.selection)
    #expect(restored.allowsBackground && restored.includeScriptImage)
    await restored.setSharing(.text)
    await restored.setExtra(\.background, enabled: true)
    #expect(restored.catalog == nil && restored.sharingMode == .text)
    let next = StudioAdvisor(registry: registry, defaults: prefs)
    #expect(next.permissions.text && !next.permissions.stills)
    #expect(!next.permissions.background && !next.permissions.scriptImage)
    await next.setSharing(.off)
    let revoked = StudioAdvisor(registry: registry, defaults: prefs)
    #expect(revoked.permissions == AIPermissions())
    #expect(await first.refreshes == 1)
    await revoked.refresh()
    #expect(revoked.permissions == AIPermissions())
    await revoked.setSharing(.text)
    #expect(revoked.permissions.text && !revoked.permissions.stills)
}

@Test(arguments: [nil, "", " \n"] as [String?])
@MainActor func missingScopeCannotAuthorizeTheNextAccount(scope: String?) async throws {
    let suite = UUID().uuidString
    let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    let first = ControlledProvider("first"), second = ControlledProvider("second")
    let registry = AIProviderRegistry(providers: [first, second])
    var choice: [String: Any] = ["modelID": "id", "efforts": ["id": "new"],
                                 "permissions": ["text": true, "stills": true, "background": true, "scriptImage": true]]
    if let scope { choice["scope"] = scope }
    var valid = choice
    valid["scope"] = "original"
    let settings: [String: Any] = ["provider": second.id, "choices": [first.id: choice, second.id: valid]]
    prefs.set(true, forKey: "watchLight")
    prefs.set(try JSONSerialization.data(withJSONObject: settings), forKey: "advisor.preferences.v1")
    let advisor = StudioAdvisor(registry: registry, defaults: prefs)
    #expect(advisor.allowsBackground)
    await advisor.connect(to: first.id)
    #expect(advisor.selection.modelID == "id" && advisor.selection.effort == "new")
    #expect(advisor.permissions == AIPermissions())
    await #expect(throws: AIError.permission) { try await DemoAnswer.get(advisor) }
    await advisor.refresh()
    #expect(advisor.permissions == AIPermissions())
    await #expect(throws: AIError.permission) { try await DemoAnswer.get(advisor) }
    #expect(await first.calls.isEmpty)
    let restored = StudioAdvisor(registry: registry, defaults: prefs)
    restored.select(provider: second.id)
    #expect(restored.allowsBackground && restored.includeScriptImage)
}

@Test @MainActor func invalidDiscoveryBlocksSharingAndConfirmedAccountSwitchRevokesIt() async throws {
    let suite = UUID().uuidString
    let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    let first = ControlledProvider("first")
    let registry = AIProviderRegistry(providers: [first])
    let advisor = StudioAdvisor(registry: registry, defaults: prefs)
    advisor.select(provider: first.id)
    await advisor.refresh()
    await advisor.setSharing(.text)
    await first.changeAccount(to: " ")
    await advisor.refresh()
    #expect(advisor.catalog == nil && advisor.permissions.text)
    await advisor.setSharing(.preview)
    #expect(!advisor.permissions.stills)
    await #expect(throws: AIError.catalog) { try await DemoAnswer.get(advisor) }
    #expect(advisor.setupIssue(for: .script) == AIError.catalog.localizedDescription)
    await first.changeAccount(to: "original")
    await advisor.refresh()
    #expect(advisor.permissions.text)
    await first.changeAccount()
    await #expect(throws: AIError.accountChanged) { try await DemoAnswer.get(advisor) }
    #expect(!advisor.permissions.text)
    #expect(!StudioAdvisor(registry: registry, defaults: prefs).permissions.text)
    #expect(await first.calls.isEmpty)
}

@Test @MainActor func staleAdvisorCannotReuseRevokedSharingOrOverwriteNewChoices() async throws {
    let suite = UUID().uuidString
    let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    let first = ControlledProvider("first")
    let registry = AIProviderRegistry(providers: [first])
    let original = StudioAdvisor(registry: registry, defaults: prefs)
    original.select(provider: first.id)
    await original.refresh()
    await original.setSharing(.text)
    let stale = StudioAdvisor(registry: registry, defaults: prefs)
    let current = StudioAdvisor(registry: registry, defaults: prefs)
    await current.setSharing(.off)
    await #expect(throws: AIError.permission) { try await DemoAnswer.get(original) }
    #expect(await first.calls.isEmpty)
    await stale.refresh()
    #expect(stale.preferencesProblem != nil && stale.permissions == AIPermissions())
    #expect(StudioAdvisor(registry: registry, defaults: prefs).permissions == AIPermissions())
}

@Test @MainActor func lateCataloguesAndCancelledRequestsCannotPublishResults() async throws {
    let suite = UUID().uuidString
    let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    let first = ControlledProvider("first"), second = ControlledProvider("second")
    let advisor = StudioAdvisor(registry: .init(providers: [first, second]), defaults: prefs)
    advisor.select(provider: first.id)
    await first.pauseNext()
    let pending = Task { await advisor.refresh() }
    while !(await first.isWaiting()) { await Task.yield() }
    advisor.select(provider: second.id)
    await advisor.refresh()
    await first.resume()
    await pending.value
    #expect(advisor.catalog?.provider == second.id)
    #expect(await first.calls.isEmpty)
    await advisor.setSharing(.text)
    await second.pauseNext()
    let answer = Task { try await DemoAnswer.get(advisor) }
    while !(await second.isWaiting()) { await Task.yield() }
    answer.cancel()
    await second.resume()
    await #expect(throws: CancellationError.self) { try await answer.value }
    #expect(advisor.lastAnswer == nil && !advisor.active)
}

@Test func ownedPipesSupportBoundedReadsAndTimeout() async throws {
    let echoed = try await AIRuntime.run(URL(fileURLWithPath: "/bin/cat"), [], seconds: 3) { stream in
        try stream.send(["value": "synthetic"])
        stream.endInput()
        return try stream.next()["value"] as? String
    }
    #expect(echoed == "synthetic")
    await #expect(throws: AIError.timeout) {
        try await AIRuntime.run(URL(fileURLWithPath: "/bin/cat"), [], seconds: 0) { try $0.readAll() }
    }
}
