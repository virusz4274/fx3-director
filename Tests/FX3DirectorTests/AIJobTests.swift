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
    func changeAccount() { account = "other account" }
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
    advisor.permit(\.text, true)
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
    advisor.permit(\.text, true)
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
