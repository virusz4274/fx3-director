import Darwin
import Foundation
import StudioCore
import Testing
@testable import FX3Director

/// Isolated synthetic archives and preferences only. No discovery, socket,
/// registration, recorder, microphone or equipment connection is started.
@MainActor private final class MCPPlanArchiveFixture {
    let suite = "MCPPlanTests.\(UUID())"
    let directory = TestScratch.parent.appendingPathComponent("MCPPlanTests-\(UUID())")
    var defaults: UserDefaults { UserDefaults(suiteName: suite)! }
    var file: URL { directory.appendingPathComponent("script.json") }
    var histories: [ShotHistoryStore] = []

    func director(simulated: Bool = false) -> Director {
        let frames = FrameStore()
        let camera = Camera(frames: frames, simulatedOnly: simulated, phones: BlackmagicPhones())
        let director = Director(camera: camera, frames: frames, defaults: defaults, directory: directory)
        histories.append(director.historyStore)
        return director
    }

    func seed() throws -> Script {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var shot = Shot(title: "Original shot", line: "Original line", framing: "", light: "", seconds: 4)
        shot.takes = 2
        shot.good = true
        var script = Script(title: "Original plan", look: "", shots: [shot])
        script.selectedShotID = shot.id
        try JSONEncoder().encode(script).write(to: file)
        return script
    }

    func clean() {
        defaults.removePersistentDomain(forName: suite)
        guard histories.allSatisfy(\.isIdleForTests) else { return }
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor struct MCPShotPlanTests {
    private func arguments(_ id: String = "review") -> AIJSON {
        ["requestId": id, "title": "New plan", "look": "Simple", "shots": [
            ["title": "Spoken", "line": "First line", "framing": "Close", "light": "Soft", "seconds": 8],
            ["title": "Silent", "line": "", "framing": "", "light": "", "seconds": 3]
        ]]
    }

    private func call(_ workspace: MCPWorkspace, _ tool: String, _ args: AIJSON,
                      from id: UUID) async throws -> AIJSON {
        let message: AIJSON = ["label": "codex", "tool": tool, "arguments": args]
        let data = try JSONSerialization.data(withJSONObject: message)
        let reply = await workspace.receive(id, data: data)
        let json = try #require(JSONSerialization.jsonObject(with: reply) as? AIJSON)
        return try #require(json["result"] as? AIJSON)
    }

    private func workspace(_ director: Director) -> MCPWorkspace {
        MCPWorkspace(director: director, reader: PrompterSession(director: director, directory: nil),
                     testPeerHealth: { _ in true })
    }

    @Test func reviewCopyDistinguishesFirstLoadFromReplacingHistory() {
        let load = MCPShotPlanReviewCopy.explanation(replacing: false)
        let replacement = MCPShotPlanReviewCopy.explanation(replacing: true)
        #expect(MCPShotPlanReviewCopy.headline(replacing: false) == "Load this shot plan?")
        #expect(MCPShotPlanReviewCopy.action(replacing: false) == "Load shot plan")
        #expect(load.contains("loads a Director shot plan") && load.contains("without starting a recording"))
        #expect(!load.contains("will be replaced"))
        #expect(MCPShotPlanReviewCopy.headline(replacing: true) == "Replace the current shot plan?")
        #expect(MCPShotPlanReviewCopy.action(replacing: true) == "Replace shot plan")
        #expect(replacement.contains("checklist progress will be replaced"))
        #expect(replacement.contains("cannot reopen that plan from the checklist"))
        #expect(replacement.contains("shot-linked attempts will no longer appear"))
        #expect(replacement.contains("Saved take logs, flags and original recordings are not deleted"))
        #expect(replacement.contains("My script draft is unchanged"))
    }

    @Test func typedProposalContainsOnlyTextUntilFreshShotsAreCreated() throws {
        let proposal = try #require(MCPShotPlan(arguments: arguments()))
        let first = proposal.makeScript(), second = proposal.makeScript()
        #expect(first.title == "New plan" && first.shots[0].line == "First line")
        #expect(first.shots[1].line.isEmpty && first.shots[1].framing.isEmpty && first.shots[1].light.isEmpty)
        #expect(Set(first.shots.map(\.id)).isDisjoint(with: Set(second.shots.map(\.id))))
        #expect(first.shots.allSatisfy { $0.takes == 0 && !$0.good })
        var injected = arguments()
        var shots = try #require(injected["shots"] as? [AIJSON])
        shots[0]["id"] = UUID().uuidString
        injected["shots"] = shots
        #expect(MCPShotPlan(arguments: injected) == nil)
    }

    @Test func uncertainArchiveMappingIsDistinctAndNeverExposesErrorContents() throws {
        // This is a pure mapping test: no archive, socket, or device is opened.
        let privatePath = "/private/SECRET-LOCATION/PRIVATE-PLAN.json"
        let error = StudioStorage.ArchiveFile.WriteMayHaveChanged(file: privatePath)
        #expect(error.localizedDescription.contains(privatePath))
        let wire = MCPPlanArchiveUncertainty.wireResult(for: error)
        #expect((wire as? [String: String]) == ["status": "outcome_unknown", "reason": "archive_unverified"])
        let local = try #require(MCPPlanArchiveUncertainty.localResult(for: wire, clientLabel: "Codex"))
        #expect(local.status == "archive_unverified")
        #expect(local.message.contains("saved shot plan may have changed"))
        #expect(local.message.contains("Reopen FX3 Director") && local.message.contains("inspect the plan"))
        #expect(!local.message.contains(privatePath) && !local.message.contains("Nothing was changed"))

        // The real response adds only the operation ID and mode to this result.
        var response = wire
        response["id"] = "generated-operation-id"
        response["mode"] = "live"
        let data = MCPReply(result: response).encoded()
        let body = try #require(JSONSerialization.jsonObject(with: data) as? AIJSON)
        let decoded = try #require(body["result"] as? [String: String])
        #expect(decoded == ["id": "generated-operation-id", "mode": "live", "status": "outcome_unknown",
                            "reason": "archive_unverified"])
        let json = String(decoding: data, as: UTF8.self)
        #expect(!json.contains(privatePath) && !json.contains("PRIVATE-PLAN") && !json.contains(error.localizedDescription))
        #expect(!json.contains("New plan") && !json.contains("First line"))

        // Pre-install cleanup failures are not reported as a cancellation, nor
        // as an installed-but-unverified archive; their details stay local.
        let cleanup = StudioStorage.ArchiveFile.CandidateCleanupFailed(file: privatePath)
        let cleanupWire = MCPPlanArchiveUncertainty.wireResult(for: cleanup)
        #expect((cleanupWire as? [String: String]) == ["status": "failed"])
        #expect(MCPPlanArchiveUncertainty.localResult(for: cleanupWire, clientLabel: "Codex")?.status == nil)
        let generic = MCPPlanArchiveUncertainty.wireResult(for: StudioStorage.Conflict(file: privatePath))
        #expect((generic as? [String: String]) == ["status": "failed"])
        #expect(MCPPlanArchiveUncertainty.localResult(for: ["status": "outcome_unknown"], clientLabel: "Codex")?.status == nil)
        #expect(MCPPlanArchiveUncertainty.localResult(for: ["status": "failed", "reason": "connection_unverified"],
                                                     clientLabel: "Codex")?.status == nil)
        #expect(MCPPlanArchiveUncertainty.localResult(for: ["status": "failed", "reason": "archive_unverified"],
                                                     clientLabel: "Codex")?.status == nil)
    }

    @Test func acceptedPlanIsPersistedBeforePublishingAndSurvivesReopen() async throws {
        let f = MCPPlanArchiveFixture()
        defer { f.clean() }
        let original = try f.seed()
        let d = f.director(), w = workspace(d), clientID = UUID()
        #expect(d.persists && d.script == original)
        w.reader.draft = "Keep separate draft"
        let oldBytes = try Data(contentsOf: f.file)
        let pending = try await call(w, "stage_shot_plan", arguments(), from: clientID)
        let id = try #require(pending["id"] as? String)
        let client = try #require(w.clients.first)
        #expect(d.script == original)
        #expect(try Data(contentsOf: f.file) == oldBytes)
        await w.accept(client, id: id)
        #expect(try await call(w, "get_operation_status", ["id": id], from: clientID)["status"] as? String == "applied")
        let accepted = try #require(d.script)
        #expect(accepted.title == "New plan" && accepted.shots.count == 2)
        #expect(accepted.shots.allSatisfy { $0.id != original.shots[0].id && $0.takes == 0 && !$0.good })
        #expect(try Data(contentsOf: f.file) != oldBytes)
        let reopened = f.director()
        #expect(reopened.script == accepted && reopened.shot?.title == "Spoken")
        #expect(w.reader.draft == "Keep separate draft" && !w.reader.active && !d.isRecording)
    }

    @Test func replacementKeepsOldFilesButNewChecklistCannotShowOldShotAttempts() async throws {
        let f = MCPPlanArchiveFixture()
        defer { f.clean() }
        let original = try f.seed()
        let oldShot = try #require(original.shots.first)
        let d = f.director(), w = workspace(d), clientID = UUID()
        let media = f.directory.appendingPathComponent("synthetic-original.mov")
        let mediaBytes = Data("Synthetic fixture, not a recording.".utf8)
        try mediaBytes.write(to: media)

        // Construct only observations; no recorder or OBS transport is used.
        let camera = UUID(), recorder = UUID(), start = Date(timeIntervalSince1970: 100)
        func route(_ since: Date?) -> RecordingRoute {
            .init(destination: .obs, camera: camera, recorder: recorder, format: "fixture", since: since)
        }
        var take = TakeCoordinator(route: route(nil), owner: .manual, shotID: oldShot.id, title: oldShot.title)
        _ = try take.arm(current: route(nil), cancelled: false)
        try take.confirm(route(start), at: start, offset: 0)
        _ = try take.requestStop(route(start), at: start.addingTimeInterval(3), explicit: true)
        try take.confirmStop(route(nil), at: start.addingTimeInterval(3), path: media.path)
        d.recordAttempt(take.record)
        try d.setTakeFlag(true, takeID: take.record.id)
        await d.historyStore.waitForWrites()
        let log = d.journalDirectory.appendingPathComponent(take.record.id.uuidString + ".json")
        let flags = f.directory.appendingPathComponent("take-flags.v1.json")
        let originalLog = try Data(contentsOf: log)
        let originalFlags = try Data(contentsOf: flags)
        #expect(d.attempts(for: oldShot.id).first?.flagged == true)

        let cancelled = try await call(w, "stage_shot_plan", arguments("cancel-old-history"), from: clientID)
        let cancelledID = try #require(cancelled["id"] as? String)
        let client = try #require(w.clients.first)
        w.cancel(client, id: cancelledID)
        #expect(client.outcomes[cancelledID]?["status"] as? String == "cancelled")
        #expect(d.script == original && d.attempts(for: oldShot.id).first?.flagged == true)

        let pending = try await call(w, "stage_shot_plan", arguments("replace-old-history"), from: clientID)
        let id = try #require(pending["id"] as? String)
        await w.accept(client, id: id)
        #expect(client.outcomes[id]?["status"] as? String == "applied")
        let newShots = try #require(d.script?.shots)
        #expect(newShots.allSatisfy { $0.id != oldShot.id && d.attempts(for: $0.id).isEmpty })
        let logAfter = try Data(contentsOf: log)
        let flagsAfter = try Data(contentsOf: flags)
        let mediaAfter = try Data(contentsOf: media)
        #expect(logAfter == originalLog && flagsAfter == originalFlags && mediaAfter == mediaBytes)

        let reopened = f.director()
        let reopenedShots = try #require(reopened.script?.shots)
        #expect(reopenedShots.allSatisfy { reopened.attempts(for: $0.id).isEmpty })
        let retained = try #require(reopened.attempts(for: oldShot.id).first)
        #expect(retained.flagged && retained.outcome == .stopped && retained.record.outputPath == media.path)
    }

    @Test func unhealthyPeerAtFinalCommitKeepsArchivePlanAndDraftWithoutClaimingDisconnect() async throws {
        let f = MCPPlanArchiveFixture()
        defer { f.clean() }
        let original = try f.seed()
        let d = f.director(), reader = PrompterSession(director: d, directory: nil)
        try #require(d.persists && d.script == original)
        let before = try Data(contentsOf: f.file)
        let revision = d.scriptRevision
        reader.draft = "Keep separate draft"
        reader.useDraft = true
        var probed = [UUID](), sawCandidate = false
        let w = MCPWorkspace(director: d, reader: reader, testPeerHealth: { id in
            probed.append(id)
            let files = (try? FileManager.default.contentsOfDirectory(atPath: f.directory.path)) ?? []
            sawCandidate = files.contains { $0.hasPrefix(".") && $0.hasSuffix(".tmp") }
            return false
        })
        let clientID = UUID()
        let pending = try await call(w, "stage_shot_plan", arguments(), from: clientID)
        let id = try #require(pending["id"] as? String)
        let client = try #require(w.clients.first)
        #expect(probed.isEmpty && client.pending?.id == id)

        // The connection remains in the workspace, modelling a physical
        // disconnect whose main-queue callback has not yet been delivered.
        await w.accept(client, id: id)
        #expect(probed == [clientID] && sawCandidate)
        #expect(w.clients.contains { $0 === client } && client.pending == nil)
        #expect(d.script == original && d.scriptRevision == revision)
        #expect(try Data(contentsOf: f.file) == before)
        #expect(reader.draft == "Keep separate draft" && reader.useDraft == true && !reader.active && !d.isRecording)
        let wire = try await call(w, "get_operation_status", ["id": id], from: clientID)
        #expect(wire["status"] as? String == "failed" && wire["reason"] as? String == "connection_unverified")
        #expect(w.reviewOutcomes.last?.status == "connection_unverified")
        #expect(w.lastOutcome.contains("verify the assistant connection") && w.lastOutcome.contains("not changed"))
        #expect(!w.lastOutcome.contains("disconnected") && !String(describing: w.reviewOutcomes).contains("New plan"))
        let files = try FileManager.default.contentsOfDirectory(atPath: f.directory.path)
        #expect(!files.contains { $0.hasPrefix(".") && $0.hasSuffix(".tmp") })

        // The probe is specific to reviewed shot plans, not draft approvals.
        let draft = try await call(w, "stage_prompter_draft", ["requestId": "draft", "text": "Another draft"], from: clientID)
        let draftID = try #require(draft["id"] as? String)
        await w.accept(client, id: draftID)
        #expect(reader.draft == "Another draft" && probed == [clientID])
        #expect(client.outcomes[draftID]?["status"] as? String == "applied")
        #expect(d.script == original)
        #expect(try Data(contentsOf: f.file) == before)
    }

    @Test(arguments: [false, true])
    func defaultPeerProbeFailsClosedWithoutASocketEvenInDemo(_ demo: Bool) async throws {
        let f = MCPPlanArchiveFixture()
        defer { f.clean() }
        _ = try f.seed()
        let d = f.director(simulated: demo), reader = PrompterSession(director: d, directory: nil)
        let previous = d.script, before = try Data(contentsOf: f.file)
        reader.draft = "Keep draft"
        // No override: a direct synthetic receive has no real peer in the
        // server, even if the camera is simulated.
        let w = MCPWorkspace(director: d, reader: reader)
        let clientID = UUID()
        let pending = try await call(w, "stage_shot_plan", arguments(), from: clientID)
        let id = try #require(pending["id"] as? String)
        let client = try #require(w.clients.first)
        await w.accept(client, id: id)
        #expect(!w.running && w.demo == demo && d.script == previous)
        #expect(try Data(contentsOf: f.file) == before && reader.draft == "Keep draft")
        #expect(client.outcomes[id]?["status"] as? String == "failed")
        #expect(client.outcomes[id]?["reason"] as? String == "connection_unverified")
        #expect(w.reviewOutcomes.last?.status == "connection_unverified")
    }

    @Test func externalArchiveChangeRejectsReviewWithoutChangingEitherVersion() async throws {
        let f = MCPPlanArchiveFixture()
        defer { f.clean() }
        let original = try f.seed()
        let d = f.director(), w = workspace(d), clientID = UUID()
        w.reader.draft = "Keep separate draft"
        let pending = try await call(w, "stage_shot_plan", arguments(), from: clientID)
        let id = try #require(pending["id"] as? String)
        let client = try #require(w.clients.first)
        var external = original
        external.title = "Changed in another window"
        let externalBytes = try JSONEncoder().encode(external)
        try externalBytes.write(to: f.file, options: .atomic)
        await w.accept(client, id: id)
        #expect(d.script == original)
        #expect(try Data(contentsOf: f.file) == externalBytes)
        #expect(try await call(w, "get_operation_status", ["id": id], from: clientID)["status"] as? String == "stale_snapshot")
        #expect(w.reader.draft == "Keep separate draft" && !d.isRecording)
    }

    @Test func corruptOrUnreadableArchiveAndDiskFailureKeepTheOldPlan() async throws {
        let f = MCPPlanArchiveFixture()
        defer { f.clean() }
        try FileManager.default.createDirectory(at: f.directory, withIntermediateDirectories: true)
        let corrupt = Data("not a script".utf8)
        try corrupt.write(to: f.file)
        let d = f.director(), w = workspace(d), clientID = UUID()
        #expect(d.script == nil && d.scriptUnreadable)
        let refused = try await call(w, "stage_shot_plan", arguments(), from: clientID)
        let client = try #require(w.clients.first)
        #expect(refused["code"] as? String == "archive_unavailable" && client.pending == nil)
        #expect(d.script == nil && d.scriptUnreadable)
        #expect(try Data(contentsOf: f.file) == corrupt)

        // An unreadable shot archive must not block the separate text draft.
        let draft = try await call(w, "stage_prompter_draft", ["requestId": "independent-draft", "text": "Reader only"],
                                   from: clientID)
        let draftID = try #require(draft["id"] as? String)
        await w.accept(client, id: draftID)
        #expect(w.reader.draft == "Reader only" && client.outcomes[draftID]?["status"] as? String == "applied")
        #expect(try Data(contentsOf: f.file) == corrupt)

        // A read-only synthetic directory makes candidate creation fail while
        // the original file stays readable. Root can bypass these permissions.
        guard geteuid() != 0 else { return }
        let separate = MCPPlanArchiveFixture()
        defer { separate.clean() }
        let original = try separate.seed()
        let live = separate.director(), other = workspace(live), otherID = UUID()
        let before = try Data(contentsOf: separate.file)
        let proposed = try await call(other, "stage_shot_plan", arguments(), from: otherID)
        let proposedID = try #require(proposed["id"] as? String)
        let otherClient = try #require(other.clients.first)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: separate.directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: separate.directory.path) }
        await other.accept(otherClient, id: proposedID)
        #expect(live.script == original)
        #expect(try Data(contentsOf: separate.file) == before)
        #expect(try await call(other, "get_operation_status", ["id": proposedID], from: otherID)["status"] as? String == "failed")
    }

    @Test func cancellationExpiryDisconnectAndDemoNeverOverwriteTheArchive() async throws {
        let f = MCPPlanArchiveFixture()
        defer { f.clean() }
        let original = try f.seed()
        let d = f.director(), w = workspace(d), clientID = UUID()
        let bytes = try Data(contentsOf: f.file)
        w.reader.draft = "Keep draft"
        let cancelled = try await call(w, "stage_shot_plan", arguments("cancel"), from: clientID)
        let client = try #require(w.clients.first)
        let cancelledID = try #require(cancelled["id"] as? String)
        w.cancel(client, id: cancelledID)
        await w.accept(client, id: cancelledID)
        let expired = try await call(w, "stage_shot_plan", arguments("expire"), from: clientID)
        let expiredID = try #require(expired["id"] as? String)
        w.expire(now: .now + .seconds(100))
        await w.accept(client, id: expiredID)
        let disconnected = try await call(w, "stage_shot_plan", arguments("disconnect"), from: clientID)
        let disconnectedID = try #require(disconnected["id"] as? String)
        w.disconnect(client)
        await w.accept(client, id: disconnectedID)
        #expect(d.script == original && w.reader.draft == "Keep draft")
        #expect(try Data(contentsOf: f.file) == bytes)

        let demo = f.director(simulated: true), demoWorkspace = workspace(demo), demoID = UUID()
        let proposal = try await call(demoWorkspace, "stage_shot_plan", arguments("demo"), from: demoID)
        let proposalID = try #require(proposal["id"] as? String)
        let demoClient = try #require(demoWorkspace.clients.first)
        await demoWorkspace.accept(demoClient, id: proposalID)
        #expect(demo.script?.title == "New plan")
        #expect(try Data(contentsOf: f.file) == bytes)
        #expect(!demo.isRecording && !demoWorkspace.reader.active)
    }
}
