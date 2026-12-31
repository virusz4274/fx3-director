import Foundation
import StudioCore
import Testing
@testable import FX3Director

/// Synthetic endpoints only. Nothing starts a discovery or real transport.
@MainActor private final class AssignmentFixtureLights: LightSession {
    var endpoints: [LightEndpoint] = (0..<2).map { index in
        LightEndpoint(session: .init(device: DeviceID("assignment-fixture-\(index)"), generation: 1),
                      name: "Fixture \(index)", reading: .init(brightness: 20),
                      capabilities: .init(intensity: 1...100))
    }
    private(set) var commands: [EndpointID] = []

    func apply(_ change: LightPatch, to target: LightEndpoint,
               permitted: @escaping @MainActor () -> Bool) async throws -> LightReceipt {
        guard permitted(), let index = endpoints.firstIndex(of: target) else { throw LightingError("Fixture changed") }
        commands.append(target.id)
        let observed = LightEndpoint(session: target.session, name: target.name,
                                     reading: .init(brightness: change.brightness ?? target.reading.brightness),
                                     capabilities: target.capabilities)
        endpoints[index] = observed
        return .init(.confirmed, observed: observed, detail: "Simulated fixture")
    }

    func close() {}
}

@MainActor private func assignmentFixtureStudio(_ defaults: UserDefaults?) -> StudioLighting {
    StudioLighting(amaran: Amaran(), makeLEDLYD: { DemoLEDLYD() }, demo: false, defaults: defaults,
                   makeWLED: { _ in throw LightingError("Unexpected WLED connection") })
}

private enum AssignmentFixtureFailure: Error { case preinstall }

@MainActor @Test func uncertainSceneSaveRetainsAssignmentsAndRethrowsTypedError() throws {
    let suite = "UncertainSceneAssignments.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    let studio = assignmentFixtureStudio(defaults)
    defer { studio.shutdown(); defaults.removePersistentDomain(forName: suite) }
    let lights = AssignmentFixtureLights()
    studio.register(lights)
    let target = lights.endpoints[0]
    studio.allowAI(false, for: target.id)
    let captured = studio.activeProfile
    let expected = LightBinding(endpoint: target.id, allowsAI: false)
    #expect(!captured.allowsAI(for: target.id))
    var saveCalled = false
    var received: StudioStorage.ArchiveFile.WriteMayHaveChanged?

    do {
        try studio.withAssignments(["key": target], captured: captured) { () -> Void in
            saveCalled = true
            // Assignments are already persisted, but not published in memory,
            // when the scene save reports its uncertain result.
            #expect(try EquipmentProfiles.load(defaults).active.bindings["key"] == expected)
            #expect(studio.activeProfile == captured)
            throw StudioStorage.ArchiveFile.WriteMayHaveChanged(file: "synthetic-scenes.json")
        }
        Issue.record("The uncertain save must not report success")
    } catch let error as StudioStorage.ArchiveFile.WriteMayHaveChanged {
        received = error
    } catch {
        Issue.record("Expected the original uncertainty, got \(error)")
    }

    #expect(saveCalled)
    let uncertainty = try #require(received)
    #expect(uncertainty.file == "synthetic-scenes.json")
    #expect(studio.bindings["key"] == expected)
    #expect(try EquipmentProfiles.load(defaults).active == studio.activeProfile)
    let warning = try #require(studio.profileProblem)
    #expect(warning.contains("may have changed"))
    #expect(warning.contains("assignments") && warning.localizedCaseInsensitiveContains("reopen"))
    #expect(studio.status == warning && studio.profileFreshnessProblem == warning)
    #expect(!studio.canEditProfiles && lights.commands.isEmpty)

    let reopened = assignmentFixtureStudio(defaults)
    defer { reopened.shutdown() }
    #expect(reopened.activeProfile == studio.activeProfile)
    #expect(reopened.bindings["key"] == expected && reopened.profileFreshnessProblem == nil)
    #expect(lights.commands.isEmpty)
}

@MainActor @Test func ordinarySceneSaveFailureRollsAssignmentsBack() throws {
    let suite = "OrdinarySceneAssignments.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    let studio = assignmentFixtureStudio(defaults)
    defer { studio.shutdown(); defaults.removePersistentDomain(forName: suite) }
    let lights = AssignmentFixtureLights()
    studio.register(lights)
    studio.bind("key", to: lights.endpoints[0].id)
    let captured = studio.activeProfile
    let addition = lights.endpoints[1]
    var saveCalled = false, originalError = false

    do {
        try studio.withAssignments(["fill": addition], captured: captured) { () -> Void in
            saveCalled = true
            #expect(try EquipmentProfiles.load(defaults).active.bindings["fill"]?.endpoint == addition.id)
            throw AssignmentFixtureFailure.preinstall
        }
        Issue.record("The failed scene save must not report success")
    } catch AssignmentFixtureFailure.preinstall {
        originalError = true
    } catch {
        Issue.record("Expected the original pre-install failure, got \(error)")
    }

    #expect(saveCalled && originalError)
    #expect(studio.activeProfile == captured)
    #expect(try EquipmentProfiles.load(defaults).active == captured)
    #expect(studio.profileProblem == nil && studio.status.isEmpty)
    let reopened = assignmentFixtureStudio(defaults)
    defer { reopened.shutdown() }
    #expect(reopened.activeProfile == captured)
    #expect(lights.commands.isEmpty)
}

@MainActor @Test func failedOrdinaryRollbackKeepsExistingWarningSemantics() throws {
    let suite = "FailedSceneAssignmentRollback.\(UUID())"
    let defaults = try #require(RejectingLightingDefaults(suiteName: suite))
    let studio = assignmentFixtureStudio(defaults)
    defer { studio.shutdown(); defaults.removePersistentDomain(forName: suite) }
    let lights = AssignmentFixtureLights()
    studio.register(lights)
    let captured = studio.activeProfile
    let target = lights.endpoints[0]

    #expect(throws: LightingError.self) {
        try studio.withAssignments(["key": target], captured: captured) { () -> Void in
            // Permit the initial assignment write, then make only its rollback fail.
            defaults.rejectedKey = EquipmentProfiles.key
            throw AssignmentFixtureFailure.preinstall
        }
    }
    #expect(studio.activeProfile == captured)
    #expect(try EquipmentProfiles.load(defaults).active.bindings["key"]?.endpoint == target.id)
    #expect(studio.profileProblem?.contains("Reopen") == true && !studio.canEditProfiles)
    #expect(lights.commands.isEmpty)
}

@MainActor @Test func failedRollbackPreservesPrivateCandidateCleanupGuidance() throws {
    let suite = "SceneAssignmentCleanup.\(UUID())"
    let defaults = try #require(RejectingLightingDefaults(suiteName: suite))
    let studio = assignmentFixtureStudio(defaults)
    defer { studio.shutdown(); defaults.removePersistentDomain(forName: suite) }
    let lights = AssignmentFixtureLights()
    studio.register(lights)
    let original = StudioStorage.ArchiveFile.CandidateCleanupFailed(file: "synthetic-scenes.json")
    var reported = ""
    do {
        try studio.withAssignments(["key": lights.endpoints[0]], captured: studio.activeProfile) { () -> Void in
            defaults.rejectedKey = EquipmentProfiles.key
            throw original
        }
        Issue.record("Rollback failure must not report success")
    } catch let error as LightingError {
        reported = error.message
    } catch {
        Issue.record("Expected rollback guidance, got \(error)")
    }
    #expect(reported.contains(original.localizedDescription))
    #expect(reported.contains("Reopen") && studio.profileProblem == reported)
    #expect(!studio.canEditProfiles && lights.commands.isEmpty)
}

@MainActor @Test func uncertainSceneSaveClearsPreviousRestoreWithoutSendingCommands() async throws {
    // No defaults means profile-warning gating cannot hide a retained restore.
    let studio = assignmentFixtureStudio(nil)
    let lights = AssignmentFixtureLights()
    studio.register(lights)
    defer { studio.shutdown() }
    studio.bind("key", to: lights.endpoints[0].id)
    let plan = try studio.plan([.init(role: "key", change: .init(brightness: 40))])
    try await studio.apply(plan).requireSuccess() // One fake-only setup command.
    #expect(studio.canRestore)
    let commandsBeforeSave = lights.commands
    let captured = studio.activeProfile
    let addition = lights.endpoints[1]

    #expect(throws: StudioStorage.ArchiveFile.WriteMayHaveChanged.self) {
        try studio.withAssignments(["fill": addition], captured: captured) { () -> Void in
            throw StudioStorage.ArchiveFile.WriteMayHaveChanged(file: "synthetic-scenes.json")
        }
    }
    #expect(studio.profileFreshnessProblem == nil && studio.canEditProfiles)
    #expect(!studio.canRestore) // The remembered report, not just its UI gate, was cleared.
    #expect(studio.bindings["fill"]?.endpoint == addition.id)
    #expect(lights.commands == commandsBeforeSave)
}
