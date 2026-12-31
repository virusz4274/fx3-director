import Foundation
import AppKit
import Combine
import StudioCore
import Testing
@testable import FX3Director

/// An in-memory light that can pause after dispatch; it never opens hardware.
@MainActor private final class MCPOutcomeLamp: LightSession {
    let device = DeviceID("synthetic-outcome-\(UUID())")
    var reading = LightPatch(brightness: 60, colour: .white(5500))
    var result: LightOutcome = .unknown
    var hold = false
    private(set) var started = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    var endpoints: [LightEndpoint] {
        [.init(session: .init(device: device, generation: 1), name: "Synthetic lamp",
               reading: reading, capabilities: .init(intensity: 1...100, kelvin: 2700...6500, kelvinStep: 100))]
    }

    func apply(_ change: LightPatch, to target: LightEndpoint,
               permitted: @escaping @MainActor () -> Bool) async throws -> LightReceipt {
        guard target == endpoints.first, permitted() else { throw LightingError("Synthetic request blocked") }
        started = true
        if hold && !released { await withCheckedContinuation { continuation = $0 } }
        if result == .confirmed {
            reading.brightness = change.brightness ?? reading.brightness
            reading.colour = change.colour ?? reading.colour
            return .init(.confirmed, observed: endpoints.first, detail: "Synthetic confirmed")
        }
        return .init(result, detail: "Synthetic result")
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }

    func close() { release() }
}

@MainActor struct MCPWorkspaceTests {
    private let first = UUID(), second = UUID()
    private let workspace: MCPWorkspace

    init() {
        let frames = FrameStore(), camera = Camera(frames: frames, simulatedOnly: true)
        let director = Director(camera: camera, frames: frames)
        let reader = PrompterSession(director: director, directory: nil)
        workspace = MCPWorkspace(director: director, reader: reader, testPeerHealth: { _ in true })
    }

    private func call(_ tool: String, _ args: AIJSON = [:], from client: UUID? = nil,
                      label: String = "codex", image: Bool = false) async throws -> AIJSON {
        let message: AIJSON = ["label": label, "tool": tool, "arguments": args]
        let bytes = try JSONSerialization.data(withJSONObject: message)
        let reply = await workspace.receive(client ?? first, data: bytes)
        let json = try #require(try JSONSerialization.jsonObject(with: reply) as? AIJSON)
        if image {
            let encoded = try #require(json["jpeg"] as? String)
            let data = try #require(Data(base64Encoded: encoded))
            #expect(NSImage(data: data) != nil)
        } else { #expect(json["jpeg"] == nil) }
        return try #require(json["result"] as? AIJSON)
    }

    private func plan(_ request: String, title: String = "Proposed plan") -> AIJSON {
        ["requestId": request, "title": title, "look": "Gentle daylight", "shots": [
            ["title": "Opening", "line": "Hello there", "framing": "Medium", "light": "Window", "seconds": 5],
            ["title": "Cutaway", "line": "", "framing": "", "light": "", "seconds": 3]
        ]]
    }

    private func existingScript() -> Script {
        Script(title: "Existing plan", look: "Original", shots: [
            Shot(title: "Old shot", line: "Keep this", framing: "", light: "", seconds: 4)
        ])
    }

    @Test func healthAndUnknownRequestsCannotReadTheStudio() async throws {
        #expect(!workspace.running)
        let health = try await call("_health")
        #expect(health["healthy"] as? Bool == true && workspace.clients.isEmpty)
        for tool in ["record", "get_script", "set_light", "approve", "read_file"] {
            let result = try await call(tool)
            #expect(result["code"] as? String == "invalid_arguments")
        }
        #expect(workspace.clients.isEmpty && !workspace.reader.active)
    }

    @Test func firstStatusIsImmediateAndSnapshotsStayOnOneConnection() async throws {
        let d = workspace.director
        d.obs.state = .ready
        d.obs.recording = true
        workspace.reader.draft = "private-dialogue"
        d.brief = "private-project"
        let status = try await call("get_studio_status")
        let client = try #require(workspace.clients.first)
        #expect(status["code"] == nil && !workspace.needsAttention)
        #expect(status["mode"] as? String == "simulated")
        #expect(status["destination"] as? String == "obs")
        #expect((status["obs"] as? AIJSON)?["recording"] as? String == "recording")
        #expect((status["camera"] as? AIJSON)?["recording"] as? String == "unknown")
        #expect(status["adjustmentsLocked"] as? Bool == true)
        #expect(!String(describing: status).contains("private-"))
        let snapshot = try #require(status["snapshotRef"] as? String)
        let labelChanged = try await call("get_camera_settings", label: "claude")
        #expect(labelChanged["code"] as? String == "permission_denied")
        let settings = try await call("get_camera_settings", from: second)
        #expect(settings["settings"] is [AIJSON])
        let result = try await call("get_lights", ["snapshotRef": snapshot], from: second)
        #expect(result["code"] as? String == "stale_snapshot")
        #expect(workspace.clients.count == 2)
        workspace.disconnect(client)
        #expect(workspace.clients.count == 1 && workspace.clients.first?.id == second)
        let reconnected = try await call("get_lights", from: UUID(), label: "claude")
        #expect(reconnected["lights"] is [AIJSON])
        let fresh = try #require(reconnected["snapshotRef"] as? String)
        #expect(fresh != snapshot)
        workspace.expire(now: .now + .seconds(100))
        #expect(workspace.clients.count == 2 && !workspace.needsAttention)
        workspace.disconnectAll()
        #expect(workspace.clients.isEmpty)
    }

    @Test func reconnectReadsImmediatelyWithoutInheritingReviews() async throws {
        let pending = try await call("stage_prompter_draft", ["requestId": "draft", "text": "A line"])
        let id = try #require(pending["id"] as? String)
        let client = try #require(workspace.clients.first)
        #expect(workspace.needsAttention && workspace.reader.draft.isEmpty)
        workspace.disconnect(client)
        let status = try await call("get_studio_status", from: second)
        #expect(status["snapshotRef"] != nil && !workspace.needsAttention)
        await workspace.accept(client, id: id)
        #expect(workspace.reader.draft.isEmpty)
        let old = try await call("get_operation_status", ["id": id], from: second)
        #expect(old["code"] as? String == "unknown_operation")
    }

    @Test func wakingWhileLockedKeepsReadsPausedUntilUnlock() async throws {
        let initial = try await call("get_studio_status")
        let snapshot = try #require(initial["snapshotRef"] as? String)
        workspace.setPaused(.screenLocked, true)
        #expect(workspace.clients.isEmpty)
        workspace.setPaused(.sleep, true)
        workspace.setPaused(.sleep, false)
        let blocked = try await call("get_studio_status", from: second)
        #expect(blocked["code"] as? String == "studio_unavailable")
        #expect(blocked["snapshotRef"] == nil && workspace.clients.isEmpty)
        workspace.setPaused(.screenLocked, false)
        let resumed = try await call("get_studio_status", from: second)
        let fresh = try #require(resumed["snapshotRef"] as? String)
        #expect(fresh != snapshot && workspace.clients.count == 1)
    }

    @Test func draftRequiresReviewAndCannotOverwriteLaterEdits() async throws {
        let reader = workspace.reader
        reader.draft = "Saved locally"
        let args: AIJSON = ["requestId": "draft-1", "text": "A new line"]
        let result = try await call("stage_prompter_draft", args)
        let client = try #require(workspace.clients.first)
        let id = try #require(result["id"] as? String)
        #expect(reader.draft == "Saved locally")
        let duplicate = try await call("stage_prompter_draft", args)
        #expect(duplicate["id"] as? String == id)
        let collision = try await call("stage_prompter_draft", ["requestId": "draft-1", "text": "Different"])
        #expect(collision["code"] as? String == "duplicate_request")
        reader.draft = "Manual edit"
        await workspace.accept(client, id: id)
        #expect(reader.draft == "Manual edit")
        let stale = try await call("get_operation_status", ["id": id])
        #expect(stale["status"] as? String == "stale_snapshot")
        let next = try await call("stage_prompter_draft", ["requestId": "draft-2", "text": "Next draft"])
        await workspace.accept(client, id: id)
        #expect(reader.draft == "Manual edit")
        let nextID = try #require(next["id"] as? String)
        await workspace.accept(client, id: nextID)
        #expect(reader.draft == "Next draft" && reader.useDraft == true)
        #expect(!reader.active && !reader.speech.active && workspace.director.script == nil)
        let foreign = try await call("get_operation_status", ["id": nextID], from: second)
        #expect(foreign["code"] as? String == "unknown_operation")
        reader.choose(.window)
        reader.start()
        defer { reader.end() }
        let blocked = try await call("stage_prompter_draft", ["requestId": "draft-3", "text": "Another draft"])
        #expect(blocked["code"] as? String == "busy")
    }

    @Test func shotPlanRequiresApprovalCreatesFreshIDsAndKeepsPlainDraft() async throws {
        let d = workspace.director, reader = workspace.reader
        d.script = existingScript()
        let old = try #require(d.script)
        reader.draft = "A separate private draft"
        reader.useDraft = true
        let args = plan("plan-1")
        let pending = try await call("stage_shot_plan", args)
        let id = try #require(pending["id"] as? String)
        let client = try #require(workspace.clients.first)
        let review = try #require(client.pending)
        #expect(pending["status"] as? String == "pending_review")
        #expect(d.script == old && reader.draft == "A separate private draft")
        #expect(!String(describing: pending).contains("Hello there"))
        if case .shotPlan(let proposal, let revision) = review.action {
            #expect(proposal.title == "Proposed plan" && proposal.look == "Gentle daylight")
            #expect(proposal.shots.count == 2 && proposal.shots[1].line.isEmpty)
            #expect(proposal.shots[1].framing.isEmpty && proposal.shots[1].light.isEmpty)
            #expect(revision == d.scriptRevision)
        } else { Issue.record("Expected an untrusted shot plan review") }
        #expect(try await call("stage_shot_plan", args)["id"] as? String == id)
        #expect(try await call("stage_shot_plan", plan("plan-1", title: "Changed"))["code"] as? String == "duplicate_request")
        await workspace.accept(client, id: id)
        let script = try #require(d.script)
        #expect(script.title == "Proposed plan" && script.look == "Gentle daylight")
        #expect(script.shots.map(\.title) == ["Opening", "Cutaway"])
        #expect(script.shots.map(\.line) == ["Hello there", ""])
        #expect(script.shots[0].framing == "Medium" && script.shots[0].light == "Window")
        #expect(script.shots.map(\.seconds) == [5, 3] && d.shotIndex == 0)
        #expect(Set(script.shots.map(\.id)).count == 2)
        #expect(Set(script.shots.map(\.id)).isDisjoint(with: Set(old.shots.map(\.id))))
        #expect(script.shots.allSatisfy { $0.takes == 0 && !$0.good })
        #expect(reader.draft == "A separate private draft" && reader.useDraft == true)
        #expect(!reader.active && !reader.speech.active && !d.isRecording)
        #expect(try await call("get_operation_status", ["id": id])["status"] as? String == "applied")
        await workspace.accept(client, id: id)
        #expect(d.script == script)
    }

    @Test func competingPlanReviewsAndEditThenRevertCannotOverwriteAPlan() async throws {
        let d = workspace.director
        d.script = existingScript()
        workspace.reader.draft = "Separate draft"
        let firstReview = try await call("stage_shot_plan", plan("first", title: "First"))
        let secondReview = try await call("stage_shot_plan", plan("second", title: "Second"), from: second, label: "claude")
        let firstID = try #require(firstReview["id"] as? String)
        let secondID = try #require(secondReview["id"] as? String)
        let firstClient = try #require(workspace.clients.first { $0.id == first })
        let secondClient = try #require(workspace.clients.first { $0.id == second })
        await workspace.accept(secondClient, id: secondID)
        let accepted = try #require(d.script)
        #expect(accepted.title == "Second")
        await workspace.accept(firstClient, id: firstID)
        #expect(d.script == accepted && workspace.reader.draft == "Separate draft")
        #expect(try await call("get_operation_status", ["id": firstID])["status"] as? String == "stale_snapshot")
        #expect(try await call("get_operation_status", ["id": secondID], from: second, label: "claude")["status"] as? String == "applied")
        let third = try await call("stage_shot_plan", plan("third", title: "Third"))
        let thirdID = try #require(third["id"] as? String)
        d.script?.shots[0].title = "Changed locally"
        d.script?.shots[0].title = accepted.shots[0].title
        #expect(d.script == accepted)
        await workspace.accept(firstClient, id: thirdID)
        #expect(d.script == accepted)
        #expect(try await call("get_operation_status", ["id": thirdID])["status"] as? String == "stale_snapshot")
    }

    @Test func cancelledExpiredDisconnectedOrLockedPlansKeepTheOldPlan() async throws {
        let d = workspace.director
        d.script = existingScript()
        let original = try #require(d.script)
        workspace.reader.draft = "Keep draft"
        let cancelled = try await call("stage_shot_plan", plan("cancel"))
        let client = try #require(workspace.clients.first)
        let cancelledID = try #require(cancelled["id"] as? String)
        workspace.cancel(client, id: cancelledID)
        await workspace.accept(client, id: cancelledID)
        #expect(try await call("get_operation_status", ["id": cancelledID])["status"] as? String == "cancelled")
        #expect(workspace.lastOutcome.contains("cancelled"))

        let expiry = try await call("stage_shot_plan", plan("expiry"))
        let expiryID = try #require(expiry["id"] as? String)
        workspace.expire(now: .now + .seconds(100))
        await workspace.accept(client, id: expiryID)
        #expect(try await call("get_operation_status", ["id": expiryID])["status"] as? String == "expired")
        #expect(workspace.lastOutcome.contains("expired"))

        let disconnect = try await call("stage_shot_plan", plan("disconnect"))
        let disconnectedID = try #require(disconnect["id"] as? String)
        workspace.disconnect(client)
        await workspace.accept(client, id: disconnectedID)
        #expect(client.outcomes[disconnectedID]?["status"] as? String == "cancelled")
        #expect(workspace.lastOutcome.contains("disconnect"))
        #expect(try await call("get_operation_status", ["id": disconnectedID], from: second)["code"] as? String == "unknown_operation")

        let locked = try await call("stage_shot_plan", plan("locked"), from: second)
        let lockedID = try #require(locked["id"] as? String)
        let newClient = try #require(workspace.clients.first { $0.id == second })
        workspace.setPaused(.screenLocked, true)
        await workspace.accept(newClient, id: lockedID)
        #expect(newClient.outcomes[lockedID]?["status"] as? String == "cancelled")
        workspace.setPaused(.screenLocked, false)
        #expect(d.script == original && workspace.reader.draft == "Keep draft" && !d.isRecording)
    }

    @Test func cancelledTaskStopAndReaderOrRecorderInterlocksKeepPlanIntact() async throws {
        let d = workspace.director, reader = workspace.reader
        d.script = existingScript()
        let original = try #require(d.script)
        reader.draft = "Separate draft"
        let first = try await call("stage_shot_plan", plan("task"))
        let client = try #require(workspace.clients.first)
        let firstID = try #require(first["id"] as? String)
        let task = Task { await workspace.accept(client, id: firstID) }
        task.cancel()
        await task.value
        #expect(d.script == original && client.outcomes[firstID]?["status"] as? String == "cancelled")

        let second = try await call("stage_shot_plan", plan("reader"))
        let secondID = try #require(second["id"] as? String)
        reader.choose(.window)
        reader.start()
        #expect(reader.active)
        await workspace.accept(client, id: secondID)
        #expect(d.script == original && client.pending?.id == secondID)
        #expect(workspace.lastOutcome.contains("reader"))
        let blocked = try await call("stage_shot_plan", plan("busy-reader"), from: self.second)
        #expect(blocked["code"] as? String == "busy")
        reader.end()
        d.countdown = 2
        await workspace.accept(client, id: secondID)
        #expect(d.script == original && client.pending?.id == secondID)
        d.countdown = nil
        await workspace.accept(client, id: secondID)
        let approved = try #require(d.script)
        #expect(approved.title == "Proposed plan" && reader.draft == "Separate draft")
        let third = try await call("stage_shot_plan", plan("stop"))
        let thirdID = try #require(third["id"] as? String)
        workspace.stop()
        await workspace.accept(client, id: thirdID)
        #expect(client.outcomes[thirdID]?["status"] as? String == "cancelled")
        #expect(workspace.lastOutcome.contains("turned off"))
        #expect(d.script == approved && reader.draft == "Separate draft" && !d.isRecording)
    }

    @Test func directSocketInputRejectsPlanInjectionAndOversizedTransport() async throws {
        var injected = plan("inject")
        var shots = try #require(injected["shots"] as? [AIJSON])
        shots[0]["id"] = UUID().uuidString
        shots[0]["good"] = true
        injected["shots"] = shots
        let rejected = try await call("stage_shot_plan", injected)
        #expect(rejected["code"] as? String == "invalid_arguments" && workspace.clients.isEmpty)
        var blank = plan("blank")
        blank["title"] = "  \n\t"
        #expect(try await call("stage_shot_plan", blank)["code"] as? String == "invalid_arguments")
        var blankShot = plan("blank-shot")
        var blankShots = try #require(blankShot["shots"] as? [AIJSON])
        blankShots[0]["title"] = "\u{00A0}\u{3000}"
        blankShot["shots"] = blankShots
        #expect(try await call("stage_shot_plan", blankShot)["code"] as? String == "invalid_arguments")
        #expect(workspace.clients.isEmpty)
        var escaped = shots[1]
        escaped["line"] = String(repeating: "\u{1}", count: 5000)
        var expanded = plan("expansion")
        expanded["shots"] = Array(repeating: escaped, count: 5)
        let tooLarge = try await call("stage_shot_plan", expanded)
        #expect(tooLarge["code"] as? String == "invalid_arguments" && workspace.clients.isEmpty)
        let message: AIJSON = ["label": "codex", "tool": "stage_shot_plan", "arguments": plan("large"),
                               "padding": String(repeating: "x", count: 512 * 1024)]
        let bytes = try JSONSerialization.data(withJSONObject: message)
        let reply = await workspace.receive(first, data: bytes)
        let json = try #require(JSONSerialization.jsonObject(with: reply) as? AIJSON)
        #expect((json["result"] as? AIJSON)?["code"] as? String == "studio_unavailable")
        #expect(workspace.clients.isEmpty && workspace.director.script == nil)
    }

    @Test func snapshotAndPendingActionsExpire() async throws {
        let status = try await call("get_studio_status")
        let client = try #require(workspace.clients.first)
        let snapshot = try #require(status["snapshotRef"] as? String)
        workspace.director.countdown = 3
        let stale = try await call("get_camera_settings", ["snapshotRef": snapshot])
        #expect(stale["code"] as? String == "stale_snapshot")
        let args: AIJSON = ["requestId": "draft", "text": "Another draft"]
        let blocked = try await call("stage_prompter_draft", args)
        #expect(blocked["code"] as? String == "busy")
        workspace.director.countdown = nil
        let pending = try await call("stage_prompter_draft", args)
        let id = try #require(pending["id"] as? String)
        workspace.expire(now: .now + .seconds(120))
        await workspace.accept(client, id: id)
        let expired = try await call("get_operation_status", ["id": id])
        #expect(expired["status"] as? String == "expired" && workspace.reader.draft.isEmpty)
    }

    @Test func sceneSharingIsExplicitAndInvalidatedOnEdit() async throws {
        let d = workspace.director
        let scene = try d.sceneLibrary.save(recipe: d.currentRecipe(name: "Confidential setup"), includesGrade: true)
        let before = try await call("get_studio_status")
        let client = try #require(workspace.clients.first)
        #expect(before["sceneRef"] == nil)
        workspace.share(scene, with: client)
        let shared = try await call("get_studio_status")
        let ref = try #require(shared["sceneRef"] as? String)
        let foreign = try await call("compare_scene", ["sceneRef": ref], from: second)
        #expect(foreign["code"] as? String == "permission_denied")
        let diff = try await call("compare_scene", ["sceneRef": ref])
        #expect(diff["differences"] != nil && !String(describing: diff).contains("Confidential"))
        _ = try d.sceneLibrary.save(id: scene.id, recipe: d.currentRecipe(name: "Updated"), includesGrade: true)
        let after = try await call("compare_scene", ["sceneRef": ref])
        #expect(after["code"] as? String == "permission_denied" && client.scene == nil)
    }

    @Test func directExposureReadingsButOneImagePerApprovalAndSource() async throws {
        let frames = workspace.director.frames
        let context = try #require(CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let frame = try #require(context.makeImage())
        frames.push(frame)
        let stats = try await call("get_frame_stats")
        #expect(stats["meanLuma"] != nil)
        let client = try #require(workspace.clients.first)
        let blocked = try await call("get_preview_frame")
        #expect(blocked["code"] as? String == "approval_required")
        workspace.allowStill(client)
        let foreign = try await call("get_preview_frame", from: second)
        #expect(foreign["code"] as? String == "approval_required")
        _ = try await call("get_preview_frame", image: true)
        let repeated = try await call("get_preview_frame")
        #expect(repeated["code"] as? String == "approval_required")
        workspace.allowStill(client)
        frames.push(frame, source: .usb(UUID()))
        let switched = try await call("get_preview_frame")
        #expect(switched["code"] as? String == "preview_unavailable")
    }

    @Test func simultaneousExpiryPublishesEachOutcomeAndDismissesIndependently() async throws {
        var publications: [[MCPReviewOutcome]] = []
        var order: [String] = []
        let observer = workspace.$reviewOutcomes.dropFirst().sink { publications.append($0); order.append("outcome") }
        let messages = workspace.$lastOutcome.dropFirst().sink { _ in order.append("message") }
        defer { observer.cancel(); messages.cancel() }
        let a = try await call("stage_prompter_draft", ["requestId": "client-a", "text": "Private alpha"])
        let b = try await call("stage_prompter_draft", ["requestId": "client-b", "text": "Private beta"],
                               from: second, label: "claude")
        let firstID = try #require(a["id"] as? String), secondID = try #require(b["id"] as? String)
        #expect((a["message"] as? String)?.contains("Review assistant request") == true)
        workspace.expire(now: .now + .seconds(120))
        let firstKey = MCPReviewOutcome.ID(clientID: first, requestID: firstID)
        let secondKey = MCPReviewOutcome.ID(clientID: second, requestID: secondID)
        #expect(publications.count == 2 && publications[0].count == 1 && publications[1].count == 2)
        #expect(order == ["outcome", "message", "outcome", "message"])
        #expect(workspace.reviewOutcomes.map(\.id) == [firstKey, secondKey])
        #expect(workspace.reviewOutcomes.map(\.status) == ["expired", "expired"])
        #expect(workspace.reviewOutcomes.map(\.clientLabel) == ["Codex", "Claude Code"])
        #expect(!String(describing: workspace.reviewOutcomes).contains("Private"))
        #expect(try await call("get_operation_status", ["id": firstID])["status"] as? String == "expired")
        #expect(try await call("get_operation_status", ["id": secondID], from: second, label: "claude")["status"] as? String == "expired")
        let lastMessage = workspace.lastOutcome
        workspace.stop()
        #expect(workspace.lastOutcome == lastMessage && workspace.reviewOutcomes.count == 2)
        workspace.dismissReviewOutcome(firstKey)
        #expect(workspace.reviewOutcomes.map(\.id) == [secondKey])
        workspace.dismissReviewOutcome(firstKey)
        #expect(workspace.reviewOutcomes.map(\.id) == [secondKey])
    }

    @Test func reviewIdentityIncludesConnectionAndARevisedOutcomeDoesNotDuplicate() async throws {
        _ = try await call("get_studio_status")
        _ = try await call("get_studio_status", from: second, label: "claude")
        let a = try #require(workspace.clients.first { $0.id == first })
        let b = try #require(workspace.clients.first { $0.id == second })
        // Synthetic equal operation IDs exercise the composite key even though
        // normally each connection receives a freshly generated UUID.
        let operation = UUID().uuidString
        let review = MCPConnection.Review(id: operation, action: .draft(text: "Private", previous: ""),
                                          expires: .now + .seconds(90))
        a.pending = review
        b.pending = review
        workspace.cancel(a, id: operation)
        workspace.cancel(b, id: operation)
        let keyA = MCPReviewOutcome.ID(clientID: first, requestID: operation)
        let keyB = MCPReviewOutcome.ID(clientID: second, requestID: operation)
        #expect(workspace.reviewOutcomes.map(\.id) == [keyA, keyB])
        // Model a later final observation for the same request; it replaces
        // only that ID and is made the most recent notice.
        a.pending = review
        workspace.disconnect(a)
        #expect(workspace.reviewOutcomes.count == 2)
        #expect(workspace.reviewOutcomes.map(\.id) == [keyB, keyA])
        #expect(workspace.reviewOutcomes.map(\.status) == ["cancelled", "disconnected"])
        workspace.dismissReviewOutcome(keyA)
        #expect(workspace.reviewOutcomes.map(\.id) == [keyB])
    }

    @Test func simultaneousDisconnectAndStopRetainSeparateNoticesWithoutChangingWireStatus() async throws {
        let a = try await call("stage_prompter_draft", ["requestId": "same", "text": "First private draft"])
        let b = try await call("stage_prompter_draft", ["requestId": "same", "text": "Second private draft"],
                               from: second, label: "claude")
        let firstID = try #require(a["id"] as? String), secondID = try #require(b["id"] as? String)
        let firstClient = try #require(workspace.clients.first { $0.id == first })
        let secondClient = try #require(workspace.clients.first { $0.id == second })
        workspace.disconnectAll()
        #expect(workspace.clients.isEmpty)
        #expect(workspace.reviewOutcomes.map(\.status) == ["disconnected", "disconnected"])
        #expect(workspace.reviewOutcomes.map(\.id) == [
            .init(clientID: first, requestID: firstID), .init(clientID: second, requestID: secondID)
        ])
        // Existing client-local MCP outcomes remain unchanged even though the
        // local notice can explain that the connection ended.
        #expect(firstClient.outcomes[firstID]?["status"] as? String == "cancelled")
        #expect(secondClient.outcomes[secondID]?["status"] as? String == "cancelled")
        #expect(workspace.reader.draft.isEmpty && !workspace.director.isRecording)

        let nextA = try await call("stage_prompter_draft", ["requestId": "new-a", "text": "Third"])
        let nextB = try await call("stage_prompter_draft", ["requestId": "new-b", "text": "Fourth"],
                                   from: second, label: "claude")
        let nextFirst = try #require(nextA["id"] as? String), nextSecond = try #require(nextB["id"] as? String)
        workspace.stop()
        #expect(workspace.reviewOutcomes.count == 4)
        #expect(workspace.reviewOutcomes.suffix(2).map(\.id) == [
            .init(clientID: first, requestID: nextFirst), .init(clientID: second, requestID: nextSecond)
        ])
        #expect(workspace.reviewOutcomes.allSatisfy { $0.status == "disconnected" })
        #expect(workspace.lastOutcome.contains("turned off"))
        #expect(!String(describing: workspace.reviewOutcomes).contains("private"))
    }

    @Test func completedCancelledAndStaleRequestsRetainOnlyGenericFinalResults() async throws {
        workspace.reader.draft = "Private existing draft"
        let cancelled = try await call("stage_prompter_draft", ["requestId": "cancel", "text": "Private proposal one"])
        let client = try #require(workspace.clients.first)
        let cancelID = try #require(cancelled["id"] as? String)
        workspace.cancel(client, id: cancelID)
        let applied = try await call("stage_prompter_draft", ["requestId": "apply", "text": "Private proposal two"])
        let appliedID = try #require(applied["id"] as? String)
        await workspace.accept(client, id: appliedID)
        let stale = try await call("stage_prompter_draft", ["requestId": "stale", "text": "Private proposal three"])
        let staleID = try #require(stale["id"] as? String)
        workspace.reader.draft = "Private manual change"
        await workspace.accept(client, id: staleID)
        #expect(workspace.reviewOutcomes.map(\.status) == ["cancelled", "applied", "stale_snapshot"])
        #expect(workspace.reviewOutcomes.map(\.id.requestID) == [cancelID, appliedID, staleID])
        #expect(workspace.reviewOutcomes.allSatisfy { $0.id.clientID == first && $0.clientLabel == "Codex" })
        #expect(!String(describing: workspace.reviewOutcomes).contains("Private"))
        await workspace.accept(client, id: appliedID)
        #expect(workspace.reviewOutcomes.count == 3 && workspace.reader.draft == "Private manual change")
    }

    @Test func blockedApprovalFeedbackIsScopedAndClearedWhenItsRequestEnds() async throws {
        workspace.reader.draft = "A local draft"
        let a = try await call("stage_shot_plan", plan("first"))
        let b = try await call("stage_prompter_draft", ["requestId": "second", "text": "Another draft"],
                               from: second, label: "claude")
        let firstID = try #require(a["id"] as? String), secondID = try #require(b["id"] as? String)
        let firstClient = try #require(workspace.clients.first { $0.id == first })
        let secondClient = try #require(workspace.clients.first { $0.id == second })
        let firstKey = MCPReviewOutcome.ID(clientID: first, requestID: firstID)
        workspace.director.countdown = 1
        await workspace.accept(firstClient, id: firstID)
        #expect(workspace.reviewFeedback?.id == firstKey && workspace.reviewFeedback?.message.contains("Finish") == true)
        #expect(firstClient.pending?.id == firstID && workspace.reviewOutcomes.isEmpty)
        workspace.cancel(secondClient, id: secondID)
        #expect(workspace.reviewFeedback?.id == firstKey && workspace.reviewOutcomes.count == 1)
        workspace.director.countdown = nil
        workspace.reader.choose(.window)
        workspace.reader.start()
        defer { workspace.reader.end() }
        await workspace.accept(firstClient, id: firstID)
        #expect(workspace.reviewFeedback?.id == firstKey && workspace.reviewFeedback?.message.contains("reader") == true)
        #expect(firstClient.pending?.id == firstID)
        workspace.cancel(firstClient, id: firstID)
        #expect(workspace.reviewFeedback == nil && workspace.reviewOutcomes.count == 2)
        #expect(workspace.reviewOutcomes.last?.status == "cancelled" && workspace.reader.draft == "A local draft")
    }

    @Test func retryingABlockedApprovalClearsFeedbackBeforeItsFinalResult() async throws {
        let proposal = try await call("stage_prompter_draft", ["requestId": "retry", "text": "A valid draft"])
        let id = try #require(proposal["id"] as? String)
        let client = try #require(workspace.clients.first)
        workspace.director.countdown = 1
        await workspace.accept(client, id: id)
        #expect(workspace.reviewFeedback?.id == MCPReviewOutcome.ID(clientID: first, requestID: id))
        #expect(workspace.reviewOutcomes.isEmpty && client.pending?.id == id)
        workspace.director.countdown = nil
        await workspace.accept(client, id: id)
        #expect(workspace.reviewFeedback == nil && workspace.reviewOutcomes.last?.status == "applied")
        #expect(workspace.reader.draft == "A valid draft")
    }

    @Test func retainedOutcomesAreBoundedAndNewestStayInOrder() async throws {
        let ids = (0..<8).map { _ in UUID() }
        var expected: [MCPReviewOutcome.ID] = []
        for index in 0..<65 {
            let clientID = ids[index % ids.count]
            let result = try await call("stage_prompter_draft", ["requestId": "bounded-\(index)", "text": "Local-only synthetic text"],
                                        from: clientID)
            let operation = try #require(result["id"] as? String)
            let client = try #require(workspace.clients.first { $0.id == clientID })
            workspace.cancel(client, id: operation)
            expected.append(.init(clientID: clientID, requestID: operation))
        }
        #expect(workspace.reviewOutcomes.count == 64)
        #expect(workspace.reviewOutcomes.map(\.id) == Array(expected.suffix(64)))
        #expect(!workspace.reviewOutcomes.contains { $0.id == expected[0] })
        #expect(workspace.reviewOutcomes.allSatisfy { $0.status == "cancelled" })
        workspace.stop()
        #expect(workspace.reviewOutcomes.count == 64)
        let dismiss = try #require(workspace.reviewOutcomes.first?.id)
        workspace.dismissReviewOutcome(dismiss)
        #expect(workspace.reviewOutcomes.count == 63 && !workspace.reviewOutcomes.contains { $0.id == dismiss })
        #expect(workspace.reader.draft.isEmpty && !workspace.director.isRecording)
    }

    @Test func inFlightResultArrivesAfterStopWithoutBeingReportedAsCancelled() async throws {
        let d = workspace.director, lamp = MCPOutcomeLamp()
        lamp.hold = true
        d.lighting.register(lamp)
        defer { lamp.release(); d.lighting.shutdown() }
        workspace.reader.draft = "Keep this draft"
        let status = try await call("get_studio_status")
        let snapshot = try #require(status["snapshotRef"] as? String)
        let lights = try await call("get_lights", ["snapshotRef": snapshot])
        let handle = try #require((lights["lights"] as? [AIJSON])?.first?["handle"] as? String)
        let proposal = try await call("propose_adjustments", ["requestId": "in-flight", "snapshotRef": snapshot,
                                                               "camera": [], "lights": [["handle": handle, "brightness": 40]]])
        let id = try #require(proposal["id"] as? String)
        let client = try #require(workspace.clients.first)
        let action = Task { await workspace.accept(client, id: id) }
        defer { action.cancel() }
        for _ in 0..<1000 {
            if lamp.started { break }
            await Task.yield()
        }
        try #require(lamp.started)
        #expect(client.pending == nil && client.outcomes[id]?["status"] as? String == "applying")
        workspace.stop()
        #expect(workspace.clients.isEmpty && workspace.reviewOutcomes.isEmpty)
        lamp.release()
        await action.value
        #expect(client.outcomes[id]?["status"] as? String == "outcome_unknown")
        #expect(workspace.reviewOutcomes.count == 1 && workspace.reviewOutcomes.first?.status == "outcome_unknown")
        #expect(workspace.reviewOutcomes.first?.id == MCPReviewOutcome.ID(clientID: first, requestID: id))
        #expect(workspace.reader.draft == "Keep this draft" && !workspace.reader.active && !d.isRecording)
    }

    @Test func partialAndFailedFakeLightResultsRemainDistinct() async throws {
        let d = workspace.director, confirmed = MCPOutcomeLamp(), failed = MCPOutcomeLamp()
        confirmed.result = .confirmed
        failed.result = .failed
        d.lighting.register(confirmed)
        d.lighting.register(failed)
        defer { d.lighting.shutdown() }
        let status = try await call("get_studio_status")
        let snapshot = try #require(status["snapshotRef"] as? String)
        let lights = try await call("get_lights", ["snapshotRef": snapshot])
        let rows = try #require(lights["lights"] as? [AIJSON])
        let handles = try rows.map { try #require($0["handle"] as? String) }
        #expect(handles.count == 2)
        let proposal = try await call("propose_adjustments", ["requestId": "partial", "snapshotRef": snapshot,
                                                               "camera": [], "lights": handles.map { ["handle": $0, "brightness": 40] }])
        let partialID = try #require(proposal["id"] as? String)
        let client = try #require(workspace.clients.first)
        await workspace.accept(client, id: partialID)
        #expect(client.outcomes[partialID]?["status"] as? String == "partial")
        #expect(workspace.reviewOutcomes.last?.status == "partial")

        let fresh = try await call("get_studio_status")
        let freshRef = try #require(fresh["snapshotRef"] as? String)
        let freshLights = try await call("get_lights", ["snapshotRef": freshRef])
        let freshRows = try #require(freshLights["lights"] as? [AIJSON])
        let failureHandle = try #require(freshRows.last?["handle"] as? String)
        let failure = try await call("propose_adjustments", ["requestId": "failed", "snapshotRef": freshRef,
                                                              "camera": [], "lights": [["handle": failureHandle, "brightness": 35]]])
        let failureID = try #require(failure["id"] as? String)
        await workspace.accept(client, id: failureID)
        #expect(client.outcomes[failureID]?["status"] as? String == "failed")
        #expect(workspace.reviewOutcomes.map(\.status) == ["partial", "failed"])
        #expect(!d.isRecording && !workspace.reader.active)
    }

    @Test func registrationHandlesSpacesAndRejectsConflicts() throws {
        let path = "/Library/Creator's Studio/FX3 Director.app/Contents/Helpers/StudioMCP"
        let setup = MCPSetup(demo: true, helper: URL(fileURLWithPath: path))
        let json = try #require(try JSONSerialization.jsonObject(with: Data(setup.genericConfig.utf8)) as? AIJSON)
        let entries = try #require(json["mcpServers"] as? AIJSON)
        #expect((entries[setup.server] as? AIJSON)?["command"] as? String == path)
        let entry: AIJSON = ["type": "stdio", "command": path, "args": ["--demo", "--label", "codex"]]
        #expect(setup.state(entry, client: .codex, previous: nil) == .same)
        #expect(setup.state(entry, client: .claude, previous: nil) == .conflict)
        let custom = entry.merging(["env": ["KEY": "private"]]) { _, new in new }
        #expect(setup.state(custom, client: .codex, previous: path) == .conflict)
        let moved = MCPSetup(demo: true, helper: URL(fileURLWithPath: "/other"))
        #expect(moved.state(entry, client: .codex, previous: nil) == .conflict)
        #expect(moved.state(entry, client: .codex, previous: path) == .moved)
        #expect(setup.registration(.claude).contains(path) && setup.server == "fx3-studio-demo")
        #expect(setup.command(.codex).contains("'\\''"))
    }
}
