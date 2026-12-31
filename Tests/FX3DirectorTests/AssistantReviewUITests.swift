import Foundation
import Testing
@testable import FX3Director

@MainActor struct AssistantReviewUITests {
    private func client(_ label: String, request: String, id: UUID = UUID()) -> MCPConnection {
        let client = MCPConnection(id, label: label)
        client.pending = .init(id: request, action: .draft(text: "Proposed lines", previous: "Existing lines"),
                               expires: .now + .seconds(90))
        client.outcomes[request] = ["id": request, "status": "pending_review"]
        return client
    }

    private func call(_ workspace: MCPWorkspace, client: UUID, tool: String, arguments: AIJSON) async throws -> AIJSON {
        let message: AIJSON = ["label": "codex", "tool": tool, "arguments": arguments]
        let bytes = try JSONSerialization.data(withJSONObject: message)
        let reply = await workspace.receive(client, data: bytes)
        let json = try #require(try JSONSerialization.jsonObject(with: reply) as? AIJSON)
        return try #require(json["result"] as? AIJSON)
    }

    @Test func reviewReturnsToEveryTabAndInspectorVisibilityWithoutSavingTheOverlay() throws {
        let suite = "AssistantReviewUITests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ui = UIState(defaults: defaults, offline: false, demo: false)
        let request = client("Codex", request: "first")
        ui.ask = "Unsent private note"
        ui.wledAddress = "Unsent address"

        for section in InspectorSection.allCases {
            for wasOpen in [false, true] {
                ui.show(section)
                ui.inspector = wasOpen
                let previous = ui.previousSettingsSection
                let savedSection = defaults.string(forKey: "workspace.section")
                #expect(defaults.object(forKey: "workspace.inspector") as? Bool == wasOpen)

                ui.openAssistantReview(clients: [request])
                ui.openAssistantReview(clients: [request]) // Repeated entry must not replace the return point.
                #expect(ui.reviewingAssistants && ui.inspector && ui.section == section)
                #expect(ui.shouldMountStudioInspector == wasOpen)
                #expect(!ui.isShowing(section) && ui.previousSettingsSection == previous)
                #expect(ui.assistantReviews.entries.count == 1)
                #expect(defaults.object(forKey: "workspace.inspector") as? Bool == wasOpen)
                #expect(defaults.string(forKey: "workspace.section") == savedSection)
                let otherWindow = UIState(defaults: defaults, offline: false, demo: false)
                #expect(!otherWindow.reviewingAssistants && otherWindow.inspector == wasOpen)

                ui.closeAssistantReview()
                #expect(!ui.reviewingAssistants && ui.inspector == wasOpen && ui.section == section)
                #expect(ui.previousSettingsSection == previous && ui.assistantReviews.entries.isEmpty)
                #expect(ui.isShowingPrompter == (wasOpen && section == .prompter))
                #expect(defaults.object(forKey: "workspace.inspector") as? Bool == wasOpen)
                #expect(defaults.string(forKey: "workspace.section") == savedSection)
                #expect(request.pending?.id == "first") // Closing is not consent or cancellation.
                #expect(request.outcomes["first"]?["status"] as? String == "pending_review")
            }
        }
        #expect(ui.ask == "Unsent private note" && ui.wledAddress == "Unsent address")
        #expect(defaults.persistentDomain(forName: suite)?.keys.contains { $0.lowercased().contains("review") } != true)
    }

    @Test func deliberateNavigationAndCameraSettingsToggleLeaveReviewSafely() throws {
        let suite = "AssistantReviewUITests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ui = UIState(defaults: defaults, offline: false, demo: false)
        let request = client("Claude Code", request: "camera")

        ui.show(.studio)
        ui.openAssistantReview(clients: [request])
        #expect(!ui.isShowing(.studio)) // The exposure-strip toggle should offer to show Studio.
        ui.show(.studio)
        #expect(ui.isShowing(.studio) && !ui.reviewingAssistants)
        #expect(request.pending?.id == "camera")

        ui.inspector = false
        ui.openAssistantReview(clients: [request])
        ui.show(.output) // View shortcuts and the recording destination menu are deliberate navigation.
        ui.closeAssistantReview() // A late Close cannot undo that navigation.
        #expect(ui.isShowing(.output) && !ui.reviewingAssistants)
        #expect(defaults.bool(forKey: "workspace.inspector"))
        #expect(defaults.string(forKey: "workspace.section") == InspectorSection.output.rawValue)

        ui.openAssistantReview(clients: [request])
        ui.inspector = false // Toolbar, View menu or the inspector's own close control.
        #expect(!ui.reviewingAssistants && !ui.inspector)
        #expect(!defaults.bool(forKey: "workspace.inspector"))
        ui.inspector = true
        #expect(ui.isShowing(.output) && request.pending?.id == "camera")
    }

    @Test func prompterNavigationAndReaderSurviveAnInspectorReview() throws {
        let frames = FrameStore()
        let camera = Camera(frames: frames, simulatedOnly: true)
        let director = Director(camera: camera, frames: frames)
        let reader = PrompterSession(director: director, directory: nil)
        reader.setDemo(true)
        reader.draft = "A private rehearsal script"
        reader.choose(.overlay)
        reader.start()
        defer { reader.end() }
        let frame = try #require(reader.frame)
        let ui = UIState(offline: true)
        ui.show(.lights)
        ui.show(.prompter)

        ui.openAssistantReview(clients: [client("Codex", request: "reader")])
        #expect(!ui.isShowingPrompter && ui.previousSettingsSection == .lights)
        #expect(reader.active && reader.destination == .overlay && reader.frame == frame)
        ui.closeAssistantReview()
        #expect(ui.isShowingPrompter && ui.previousSettingsSection == .lights)
        #expect(reader.active && reader.frame == frame && reader.draft == "A private rehearsal script")

        ui.openAssistantReview(clients: [])
        ui.togglePrompter() // The toolbar opens Prompter, not the tab beneath the covered reader.
        #expect(ui.isShowingPrompter && ui.previousSettingsSection == .lights)
        ui.togglePrompter()
        #expect(ui.isShowing(.lights) && reader.active && reader.frame == frame)
    }

    @Test func reviewKeepsRecordingShortcutsButOtherSheetsKeepTheirExistingGuards() {
        let ui = UIState(offline: true)
        let request = client("Codex", request: "shortcuts")
        ui.inspector = false
        ui.openAssistantReview(clients: [request])
        #expect(ui.recordingShortcutsAllowed(phoneConnection: false))
        #expect(!ui.recordingShortcutsAllowed(phoneConnection: true))

        ui.showLibrary = true
        #expect(!ui.reviewingAssistants && !ui.inspector)
        #expect(!ui.recordingShortcutsAllowed(phoneConnection: false))
        ui.showLibrary = false
        ui.openAssistantReview(clients: [request])
        ui.showAssistants = true
        #expect(!ui.reviewingAssistants && !ui.inspector)
        #expect(!ui.recordingShortcutsAllowed(phoneConnection: false))
        ui.showAssistants = false
        #expect(ui.recordingShortcutsAllowed(phoneConnection: false) && request.pending?.id == "shortcuts")
    }

    @Test func settingsHandoffWaitsForDismissalAndRetainsAnExpiredRequest() throws {
        let suite = "AssistantReviewUITests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ui = UIState(defaults: defaults, offline: false, demo: false)
        let first = client("Codex", request: "expires-during-dismissal")
        let second = client("Claude Code", request: "arrives-during-dismissal")
        ui.show(.lights)
        ui.inspector = false
        ui.showAssistants = true
        ui.prepareAssistantReviewAfterSettings(clients: [first])
        #expect(!ui.reviewingAssistants && !ui.inspector)
        #expect(!ui.recordingShortcutsAllowed(phoneConnection: false) && first.pending != nil)

        first.pending = nil
        first.outcomes["expires-during-dismissal"] = ["status": "expired"]
        ui.showAssistants = false
        ui.assistantSettingsDidClose(clients: [first, second])
        #expect(ui.reviewingAssistants && ui.inspector && !ui.shouldMountStudioInspector)
        #expect(ui.recordingShortcutsAllowed(phoneConnection: false))
        #expect(ui.assistantReviews.entries.count == 2)
        #expect(ui.assistantReviews.entries[0].status(in: [first, second]) == .expired)
        #expect(ui.assistantReviews.entries[1].status(in: [first, second]) == .pending)
        #expect(!defaults.bool(forKey: "workspace.inspector"))
        ui.closeAssistantReview()
        #expect(!ui.inspector && ui.section == .lights && second.pending != nil)

        // A normal settings dismissal, or a duplicate dismissal, must not reopen review.
        ui.assistantSettingsDidClose(clients: [second])
        #expect(!ui.reviewingAssistants && !ui.inspector)
        ui.showAssistants = true
        ui.showAssistants = false
        ui.assistantSettingsDidClose(clients: [second])
        #expect(!ui.reviewingAssistants && !ui.inspector)
    }

    @Test func compactActivityOffersTheAppropriateReviewAndUpdateActions() {
        let empty = AssistantReviewActivityState(pendingCount: 0, outcomeCount: 0, applyingCount: 0, hasFeedback: false)
        #expect(!empty.isVisible && !empty.canReview && !empty.canViewUpdates)

        let pending = AssistantReviewActivityState(pendingCount: 2, outcomeCount: 0, applyingCount: 0, hasFeedback: true)
        #expect(pending.isVisible && pending.canReview && !pending.canViewUpdates)
        #expect(pending.summary == "2 assistant requests waiting")

        let updates = AssistantReviewActivityState(pendingCount: 0, outcomeCount: 2, applyingCount: 0, hasFeedback: false)
        #expect(updates.isVisible && !updates.canReview && updates.canViewUpdates)
        #expect(updates.summary == "2 assistant updates")

        let both = AssistantReviewActivityState(pendingCount: 1, outcomeCount: 1, applyingCount: 0, hasFeedback: false)
        #expect(both.isVisible && both.canReview && both.canViewUpdates)
        #expect(both.summary == "Assistant request waiting")

        let applying = AssistantReviewActivityState(pendingCount: 0, outcomeCount: 0, applyingCount: 1, hasFeedback: false)
        #expect(applying.isVisible && !applying.canReview && applying.canViewUpdates)
        #expect(applying.summary == "Assistant request in progress")

        let feedback = AssistantReviewActivityState(pendingCount: 0, outcomeCount: 0, applyingCount: 0, hasFeedback: true)
        #expect(feedback.isVisible && !feedback.canReview && feedback.canViewUpdates)
    }

    @Test func individualOutcomePresentationIsGenericAndKeepsRequestIdentity() {
        let first = UUID(uuidString: "00000001-0000-4000-8000-000000000001")!
        let second = UUID(uuidString: "00000002-0000-4000-8000-000000000002")!
        let outcomes = [
            MCPReviewOutcome(id: .init(clientID: first, requestID: "PRIVATE-OPERATION-ONE"),
                             clientLabel: "Codex", status: "cancelled"),
            MCPReviewOutcome(id: .init(clientID: first, requestID: "PRIVATE-OPERATION-TWO"),
                             clientLabel: "Codex", status: "cancelled"),
            MCPReviewOutcome(id: .init(clientID: second, requestID: "PRIVATE-OPERATION-ONE"),
                             clientLabel: "Codex", status: "cancelled")
        ]
        let presented = outcomes.map(AssistantReviewOutcomePresentation.init)
        #expect(Set(presented.map(\.id)).count == 3)
        #expect(presented[0].clientName == "Codex · connection 00000001")
        #expect(presented[2].clientName == "Codex · connection 00000002")
        #expect(presented.allSatisfy { $0.status == .cancelled })
        #expect(presented[0].status.message == presented[1].status.message)
        for (outcome, item) in zip(outcomes, presented) {
            let visible = item.clientName + " " + item.status.message
            #expect(!visible.contains(outcome.id.requestID) && !visible.contains("Proposed lines"))
        }

        let statuses: [(String, AssistantReviewStatus)] = [
            ("applied", .applied), ("cancelled", .cancelled), ("expired", .expired),
            ("disconnected", .disconnected), ("stale_snapshot", .stale), ("busy", .busy),
            ("partial", .partial), ("outcome_unknown", .uncertain),
            ("failed", .failed), ("permission_denied", .failed), ("connection_unverified", .connectionUnverified),
            ("archive_unverified", .archiveUnverified)
        ]
        for (code, expected) in statuses {
            let outcome = MCPReviewOutcome(id: outcomes[0].id, clientLabel: "Codex", status: code)
            #expect(AssistantReviewOutcomePresentation(outcome).status == expected)
        }
        let unverified = MCPReviewOutcome(id: outcomes[0].id, clientLabel: "Codex", status: "connection_unverified")
        let notice = AssistantReviewOutcomePresentation(unverified)
        #expect(notice.status.message.contains("verify the assistant connection"))
        #expect(notice.status.message.contains("shot plan was not changed"))
        #expect(!notice.status.message.contains("disconnected") && !notice.status.message.contains("PRIVATE"))
    }

    @Test func uncertainArchiveGetsAPlanSpecificContentFreeNoticeEvenAfterDisconnect() throws {
        let privatePath = "/private/SECRET-LOCATION/PRIVATE-PLAN.json"
        let error = StudioStorage.ArchiveFile.WriteMayHaveChanged(file: privatePath)
        let wire = MCPPlanArchiveUncertainty.wireResult(for: error)
        let local = try #require(MCPPlanArchiveUncertainty.localResult(for: wire, clientLabel: "Codex"))
        let request = client("Codex", request: "PRIVATE-OPERATION")
        var session = AssistantReviewSession()
        let captured = session.capture([request])
        #expect(captured)
        request.pending = nil
        request.outcomes["PRIVATE-OPERATION"] = wire
        let entry = try #require(session.entries.first)
        #expect(entry.status(in: [request]) == .archiveUnverified)
        #expect(entry.status(in: []) == .archiveUnverified)

        let outcome = MCPReviewOutcome(id: entry.outcomeID, clientLabel: request.label, status: local.status)
        let notice = AssistantReviewOutcomePresentation(outcome)
        #expect(notice.status == .archiveUnverified && notice.status.symbol == "exclamationmark.triangle")
        #expect(notice.status.message == MCPPlanArchiveUncertainty.message)
        #expect(local.message == "Codex: \(notice.status.message)")
        #expect(notice.status.message.contains("saved shot plan may have changed"))
        #expect(notice.status.message.contains("Reopen FX3 Director") && notice.status.message.contains("inspect the plan"))
        #expect(!notice.status.message.contains("Nothing was changed") && !notice.status.message.contains("equipment"))
        #expect(!(notice.clientName + notice.status.message).contains("PRIVATE"))
        #expect(!(notice.clientName + notice.status.message).contains(privatePath))

        // Existing equipment and connection outcomes retain their own wording.
        request.outcomes["PRIVATE-OPERATION"] = ["status": "outcome_unknown"]
        #expect(entry.status(in: [request]) == .uncertain)
        #expect(entry.status(in: [request]).message.contains("equipment"))
        let connection = AssistantReviewStatus(code: "connection_unverified", connected: true, pending: false)
        #expect(connection == .connectionUnverified && connection.message.contains("shot plan was not changed"))
    }

    @Test func closedReviewTracksAnInFlightRequestUntilItsFinalOutcome() throws {
        let suite = "AssistantReviewUITests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ui = UIState(defaults: defaults, offline: false, demo: false)
        let request = client("Codex", request: "late-application")
        ui.show(.lights)
        ui.inspector = false
        ui.openAssistantReview(clients: [request])
        ui.closeAssistantReview() // Approval can start just after this close.
        #expect(ui.assistantReviews.entries.isEmpty && ui.assistantReviewWatch.entries.count == 1)
        #expect(request.pending?.id == "late-application")

        request.pending = nil
        request.outcomes["late-application"] = ["status": "applying"]
        let watched = try #require(ui.assistantReviewWatch.entries.first)
        #expect(watched.isApplying)
        let activity = AssistantReviewActivityState(pendingCount: 0, outcomeCount: 0,
                                                    applyingCount: ui.assistantReviewWatch.entries.count,
                                                    hasFeedback: false)
        #expect(activity.canViewUpdates && !activity.canReview)
        ui.openAssistantReview(clients: []) // A disconnected in-flight client remains identifiable.
        let inFlight = try #require(ui.assistantReviews.entries.first)
        #expect(inFlight.status(in: []) == .applyingDisconnected)
        #expect(inFlight.status(in: []).message.contains("not yet confirmed"))
        #expect(!inFlight.status(in: []).message.contains("Proposed lines"))
        #expect(ui.recordingShortcutsAllowed(phoneConnection: false))

        request.outcomes["late-application"] = ["status": "applied"]
        let outcome = MCPReviewOutcome(id: .init(clientID: request.id, requestID: "late-application"),
                                       clientLabel: request.label, status: "applied")
        ui.reconcileAssistantReviewOutcomes([outcome])
        #expect(ui.assistantReviews.entries.isEmpty && ui.assistantReviewWatch.entries.isEmpty)
        ui.closeAssistantReview()
        ui.reconcileAssistantReviewOutcomes([]) // Dismissing the retained record must not revive it.
        ui.openAssistantReview(clients: [request])
        #expect(ui.assistantReviews.entries.isEmpty)
        ui.closeAssistantReview()
        #expect(!ui.inspector && ui.section == .lights)
        #expect(!defaults.bool(forKey: "workspace.inspector"))
        #expect(defaults.string(forKey: "workspace.section") == InspectorSection.lights.rawValue)
        #expect(defaults.persistentDomain(forName: suite)?.keys.contains { $0.lowercased().contains("review") } != true)
    }

    @Test func expiredRequestsRemainIndividuallyReachableAfterReviewCloses() async throws {
        let frames = FrameStore()
        let camera = Camera(frames: frames, simulatedOnly: true)
        let director = Director(camera: camera, frames: frames)
        let reader = PrompterSession(director: director, directory: nil)
        let workspace = MCPWorkspace(director: director, reader: reader)
        reader.draft = "Private existing draft"
        let first = UUID(uuidString: "00000001-0000-4000-8000-000000000001")!
        let second = UUID(uuidString: "00000002-0000-4000-8000-000000000002")!
        let a = try await call(workspace, client: first, tool: "stage_prompter_draft",
                               arguments: ["requestId": "one", "text": "Private proposal one"])
        let b = try await call(workspace, client: second, tool: "stage_prompter_draft",
                               arguments: ["requestId": "two", "text": "Private proposal two"])
        let firstID = try #require(a["id"] as? String)
        let secondID = try #require(b["id"] as? String)
        let firstKey = MCPReviewOutcome.ID(clientID: first, requestID: firstID)
        let secondKey = MCPReviewOutcome.ID(clientID: second, requestID: secondID)
        #expect(a["status"] as? String == "pending_review" && b["status"] as? String == "pending_review")

        let ui = UIState(offline: true)
        ui.openAssistantReview(clients: workspace.clients)
        ui.closeAssistantReview()
        #expect(ui.assistantReviewWatch.entries.count == 2 && reader.draft == "Private existing draft")
        workspace.expire(now: .now + .seconds(120))
        ui.reconcileAssistantReviewOutcomes(workspace.reviewOutcomes)
        #expect(ui.assistantReviewWatch.entries.isEmpty && !workspace.needsAttention)
        #expect(workspace.reviewOutcomes.map(\.id) == [firstKey, secondKey])
        #expect(workspace.reviewOutcomes.map(\.status) == ["expired", "expired"])

        func activity() -> AssistantReviewActivityState {
            .current(workspace: workspace, ui: ui)
        }
        #expect(activity().canViewUpdates && !activity().canReview)
        #expect(activity().summary == "2 assistant updates")
        let presented = workspace.reviewOutcomes.map(AssistantReviewOutcomePresentation.init)
        try #require(presented.count == 2)
        #expect(presented[0].clientName != presented[1].clientName)
        #expect(presented.allSatisfy { !$0.status.message.contains("Private") })

        workspace.dismissReviewOutcome(firstKey)
        #expect(workspace.reviewOutcomes.map(\.id) == [secondKey] && activity().canViewUpdates)
        workspace.dismissReviewOutcome(firstKey) // A stale dismissal cannot remove another update.
        #expect(workspace.reviewOutcomes.map(\.id) == [secondKey])
        workspace.dismissReviewOutcome(secondKey)
        #expect(!activity().isVisible)
        let firstWire = try await call(workspace, client: first, tool: "get_operation_status", arguments: ["id": firstID])
        let secondWire = try await call(workspace, client: second, tool: "get_operation_status", arguments: ["id": secondID])
        #expect(firstWire["status"] as? String == "expired" && secondWire["status"] as? String == "expired")
        #expect(reader.draft == "Private existing draft" && !director.isRecording)
    }

    @Test func unverifiedPlanConnectionShowsADismissibleSpecificOutcome() async throws {
        let frames = FrameStore()
        let camera = Camera(frames: frames, simulatedOnly: true)
        let director = Director(camera: camera, frames: frames)
        let reader = PrompterSession(director: director, directory: nil)
        let workspace = MCPWorkspace(director: director, reader: reader, testPeerHealth: { _ in false })
        let original = Script(title: "Private current plan", look: "", shots: [
            Shot(title: "Existing shot", line: "Existing line", framing: "", light: "", seconds: 3)
        ])
        director.script = original
        reader.draft = "Private separate draft"
        let connection = UUID()
        let proposal = try await call(workspace, client: connection, tool: "stage_shot_plan", arguments: [
            "requestId": "private-request", "title": "Private proposal", "look": "", "shots": [
                ["title": "New shot", "line": "Private dialogue", "framing": "", "light": "", "seconds": 3]
            ]
        ])
        let id = try #require(proposal["id"] as? String)
        let client = try #require(workspace.clients.first)
        let ui = UIState(offline: true)
        ui.openAssistantReview(clients: workspace.clients)
        ui.closeAssistantReview()
        await workspace.accept(client, id: id)
        ui.reconcileAssistantReviewOutcomes(workspace.reviewOutcomes)
        let outcome = try #require(workspace.reviewOutcomes.first)
        let notice = AssistantReviewOutcomePresentation(outcome)
        #expect(outcome.id == MCPReviewOutcome.ID(clientID: connection, requestID: id))
        #expect(notice.status == .connectionUnverified && notice.status.message.contains("shot plan was not changed"))
        #expect(notice.status.message.contains("verify the assistant connection") && !notice.status.message.contains("Private"))
        #expect(client.outcomes[id]?["status"] as? String == "failed")
        #expect(client.outcomes[id]?["reason"] as? String == "connection_unverified")
        #expect(AssistantReviewActivityState.current(workspace: workspace, ui: ui).canViewUpdates)
        #expect(ui.assistantReviewWatch.entries.isEmpty && director.script == original && reader.draft == "Private separate draft")
        workspace.dismissReviewOutcome(outcome.id)
        #expect(!AssistantReviewActivityState.current(workspace: workspace, ui: ui).isVisible)
        #expect(!director.isRecording && !reader.active)
    }

    @Test func pendingBusyFeedbackIsReachableWithoutBecomingAFinalUpdate() async throws {
        let frames = FrameStore()
        let camera = Camera(frames: frames, simulatedOnly: true)
        let director = Director(camera: camera, frames: frames)
        let reader = PrompterSession(director: director, directory: nil)
        let workspace = MCPWorkspace(director: director, reader: reader)
        reader.draft = "Private original"
        let connection = UUID()
        let proposal = try await call(workspace, client: connection, tool: "stage_prompter_draft",
                                      arguments: ["requestId": "busy", "text": "Private proposal"])
        let id = try #require(proposal["id"] as? String)
        let request = try #require(workspace.clients.first)
        let ui = UIState(offline: true)
        ui.openAssistantReview(clients: workspace.clients)
        director.countdown = 1
        await workspace.accept(request, id: id)
        let feedback = try #require(workspace.reviewFeedback)
        #expect(feedback.id == MCPReviewOutcome.ID(clientID: connection, requestID: id))
        #expect(feedback.message.contains("Codex") && !feedback.message.contains("Private"))
        #expect(request.pending?.id == id && workspace.reviewOutcomes.isEmpty)
        let activity = AssistantReviewActivityState.current(workspace: workspace, ui: ui)
        #expect(activity.canReview && activity.isVisible)
        ui.closeAssistantReview()
        #expect(ui.assistantReviewWatch.entries.count == 1 && request.pending?.id == id)
        director.countdown = nil
        workspace.cancel(request, id: id)
        ui.reconcileAssistantReviewOutcomes(workspace.reviewOutcomes)
        #expect(workspace.reviewFeedback == nil && workspace.reviewOutcomes.first?.status == "cancelled")
        #expect(ui.assistantReviewWatch.entries.isEmpty)
        let cancelled = AssistantReviewActivityState.current(workspace: workspace, ui: ui)
        #expect(cancelled.canViewUpdates && !cancelled.canReview)
        let firstMessage = workspace.lastOutcome
        workspace.dismissReviewOutcome(feedback.id)
        #expect(workspace.reviewOutcomes.isEmpty && workspace.reviewFeedback == nil)

        let repeated = try await call(workspace, client: connection, tool: "stage_prompter_draft",
                                      arguments: ["requestId": "busy-again", "text": "Private proposal"])
        let repeatedID = try #require(repeated["id"] as? String)
        ui.openAssistantReview(clients: workspace.clients)
        ui.closeAssistantReview()
        workspace.cancel(request, id: repeatedID)
        ui.reconcileAssistantReviewOutcomes(workspace.reviewOutcomes)
        let next = try #require(workspace.reviewOutcomes.first)
        #expect(workspace.lastOutcome == firstMessage && next.id != feedback.id && next.status == "cancelled")
        let repeatedActivity = AssistantReviewActivityState.current(workspace: workspace, ui: ui)
        #expect(repeatedActivity.canViewUpdates && ui.assistantReviewWatch.entries.isEmpty)
        #expect(reader.draft == "Private original" && !director.isRecording)
    }

    @Test func demoAndOfflineReviewDoNotChangeRealDisplayPreferences() throws {
        let suite = "AssistantReviewUITests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ui = UIState(defaults: defaults, offline: false, demo: false)
        ui.show(.director)
        ui.inspector = false
        ui.openAssistantReview(clients: [client("Codex", request: "demo")])
        ui.setDemo(true)
        #expect(!ui.reviewingAssistants && !ui.inspector)
        ui.show(.output)
        ui.openAssistantReview(clients: [])
        ui.closeAssistantReview()
        #expect(defaults.string(forKey: "workspace.section") == InspectorSection.director.rawValue)
        #expect(!defaults.bool(forKey: "workspace.inspector"))
        ui.setDemo(false)
        #expect(ui.section == .director && !ui.inspector)

        let offline = UIState(defaults: defaults, offline: true, demo: false)
        offline.openAssistantReview(clients: [])
        offline.show(.lights)
        #expect(defaults.string(forKey: "workspace.section") == InspectorSection.director.rawValue)
        #expect(!defaults.bool(forKey: "workspace.inspector"))
    }

    @Test func multipleClientsKeepSeparatePendingAndOutcomeStates() throws {
        let first = client("Codex", request: "same-id", id: UUID(uuidString: "00000001-0000-4000-8000-000000000001")!)
        let second = client("Codex", request: "same-id", id: UUID(uuidString: "00000002-0000-4000-8000-000000000002")!)
        var session = AssistantReviewSession()
        #expect(AssistantReviewSession.pendingCount(in: [first, second]) == 2)
        let initiallyCaptured = session.capture([first, second])
        let recaptured = session.capture([first, second])
        #expect(initiallyCaptured && !recaptured && session.entries.count == 2)
        #expect(session.entries[0].id != session.entries[1].id)
        #expect(session.entries[0].clientName != session.entries[1].clientName)
        #expect(session.entries.allSatisfy { $0.status(in: [first, second]) == .pending })

        first.pending = nil
        first.outcomes["same-id"] = ["status": "stale_snapshot"]
        second.pending = nil
        second.outcomes["same-id"] = ["status": "expired"]
        #expect(AssistantReviewSession.pendingCount(in: [first, second]) == 0)
        #expect(session.entries[0].status(in: [first, second]) == .stale)
        #expect(session.entries[1].status(in: [first, second]) == .expired)

        first.pending = .init(id: "next", action: .draft(text: "Another", previous: "Existing lines"),
                              expires: .now + .seconds(90))
        first.outcomes["next"] = ["status": "pending_review"]
        let capturedNext = session.capture([first, second])
        #expect(capturedNext && session.entries.count == 3)
        #expect(session.entries[0].status(in: [first, second]) == .stale)
        #expect(session.entries[2].status(in: [first, second]) == .pending)

        first.pending = nil
        first.outcomes["next"] = ["status": "cancelled"]
        #expect(session.entries[2].status(in: [second]) == .disconnected)
        #expect(session.entries[2].status(in: [second]).message.contains("disconnected"))
        #expect(session.entries[1].status(in: [second]) == .expired)
    }

    @Test func inFlightDisconnectIsNeverReportedAsACancelledChange() {
        let request = client("Local client", request: "changing")
        var session = AssistantReviewSession()
        session.capture([request])
        request.pending = nil
        request.outcomes["changing"] = ["status": "applying"]
        let entry = session.entries[0]
        #expect(entry.status(in: [request]) == .applying)
        #expect(entry.status(in: []) == .applyingDisconnected)
        #expect(entry.status(in: []).message.contains("not yet confirmed"))
        request.outcomes["changing"] = ["status": "outcome_unknown"]
        #expect(entry.status(in: []) == .uncertain)
        request.outcomes["changing"] = ["status": "partial"]
        #expect(entry.status(in: []) == .partial)
        request.outcomes["changing"] = ["status": "applied"]
        #expect(entry.status(in: []) == .applied)
        request.outcomes["changing"] = ["status": "failed"]
        #expect(entry.status(in: []) == .failed)
    }

    @Test func replacedOrMissingPendingRequestCannotLookApproved() {
        let request = client("Codex", request: "old")
        var session = AssistantReviewSession()
        session.capture([request])
        request.pending = .init(id: "new", action: .draft(text: "New", previous: "Existing lines"),
                                expires: .now + .seconds(90))
        #expect(session.entries[0].status(in: [request]) == .unavailable)
        let capturedNew = session.capture([request])
        #expect(capturedNew)
        #expect(session.entries[1].status(in: [request]) == .pending)
        #expect(session.entries[0].status(in: []) == .disconnected)
        #expect(AssistantReviewStatus(code: "unexpected", connected: true, pending: false) == .unavailable)
    }
}
