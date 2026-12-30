import StudioCore
import Testing

private let textOnly = AIModel(id: "a", invocation: "stable", label: "Shared", isDefault: true, imageLimit: 0)
private let visual = AIModel(id: "b", invocation: "current", label: "Shared", resolved: "exact",
                             efforts: ["deep", "future"], imageLimit: 3)

@Test func catalogueUsesProviderAndIDInsteadOfLabel() throws {
    let catalog = try AIModelCatalog(provider: "first", scope: "account", models: [textOnly, visual])
    let saved = AISelection(provider: "first", modelID: "b", effort: "future")
    #expect(try catalog.resolve(saved) == visual)
    #expect(try catalog.resolve(.init(provider: "first")) == textOnly)
    #expect(throws: AIError.accountChanged) { try catalog.resolve(.init(provider: "second", modelID: "b")) }
    #expect(throws: AIError.effort) { try catalog.resolve(.init(provider: "first", modelID: "b", effort: "old")) }
    let retired = try AIModelCatalog(provider: "first", scope: "account", models: [textOnly])
    #expect(throws: AIError.retired) { try retired.resolve(saved) }
    #expect(throws: AIError.catalog) { try AIModelCatalog(provider: "p", scope: "", models: []) }
    #expect(throws: AIError.catalog) { try AIModelCatalog(provider: "p", scope: "", models: [visual, visual]) }
}

@Test func sharingIsExplicitAndTaskSpecific() throws {
    let catalog = try AIModelCatalog(provider: "p", scope: "a", models: [textOnly, visual])
    let simple = try AIJob(selection: .init(provider: "p"), catalog: catalog)
    var job = try AIJob(selection: .init(provider: "p", modelID: "b"), catalog: catalog)
    var consent = AIPermissions()
    #expect(throws: AIError.permission) { try simple.check(.script, images: 0, permissions: consent) }
    consent.text = true
    try simple.check(.script, images: 0, permissions: consent)
    #expect(throws: AIError.permission) { try job.check(.look, images: 1, permissions: consent) }
    consent.stills = true
    #expect(throws: AIError.unsupported) { try simple.check(.look, images: 1, permissions: consent) }
    #expect(throws: AIError.unsupported) { try job.check(.review, images: 0, permissions: consent) }
    #expect(throws: AIError.unsupported) { try job.check(.direction, images: 4, permissions: consent) }
    #expect(throws: AIError.permission) { try job.check(.drift, images: 1, permissions: consent) }
    #expect(throws: AIError.permission) { try job.check(.script, images: 1, permissions: consent) }
    consent.scriptImage = true
    consent.background = true
    for task in AdvisorTask.allCases {
        for count in task.images { try job.check(task, images: count, permissions: consent) }
    }
    try job.accept(reported: nil)
    #expect(job.reportedModel == nil)
    try job.accept(reported: "exact")
    #expect(throws: AIError.rerouted) { try job.accept(reported: "replacement") }
}
