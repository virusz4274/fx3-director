import Foundation
import StudioCore
import Testing
@testable import FX3Director

@MainActor private final class ChecklistRequestProbe {
    var commands: [String] = []
}

/// All checklist UI action tests use in-memory plans and a transport which
/// records unexpected requests instead of contacting OBS or equipment.
@MainActor private final class ChecklistUIFixture {
    let director: Director
    let reader: PrompterSession
    let requests: ChecklistRequestProbe

    init() {
        let frames = FrameStore()
        let camera = Camera(frames: frames, simulatedOnly: true)
        camera.wantsLiveView = false
        let probe = ChecklistRequestProbe()
        let obs = OBS(transport: { name, _ in
            probe.commands.append(name)
            throw CameraError("Unexpected OBS request in checklist test")
        })
        let defaults = UserDefaults(suiteName: "ShotChecklistUI.\(UUID())")!
        let directory = TestScratch.parent.appendingPathComponent(UUID().uuidString)
        let director = Director(camera: camera, frames: frames, obs: obs, defaults: defaults, directory: directory)
        let speech = PrompterSpeech { _, _, _ in throw PrompterSpeechError("Unexpected microphone use") }
        let web = PrompterWeb(address: { Issue.record("Unexpected browser startup"); return nil })
        self.director = director
        self.reader = PrompterSession(director: director, directory: nil, speech: speech, web: web)
        self.requests = probe
    }

    @discardableResult func installShots(_ count: Int = 2) -> [Shot] {
        let shots = (1...count).map { number in
            Shot(title: "Shot \(number)", line: "Words for shot \(number)", framing: "Frame \(number)",
                 light: "Light \(number)", seconds: 8)
        }
        director.script = Script(title: "Checklist", look: "", shots: shots)
        return shots
    }
}

@MainActor private func makeChecklistDraft(_ state: ChecklistViewState, kind: ChecklistEditor.Kind,
                                            context: ShotChecklistActions.Context, label: String) -> ChecklistEditor {
    let editor = ChecklistEditor(kind: kind, context: context,
                                 fields: ShotFields(title: "Saved shot", line: "Saved line", framing: "Saved frame",
                                                    light: "Saved light", seconds: 8),
                                 planTitle: "Saved plan", planLook: "Saved look")
    editor.title = "\(label) shot title"
    editor.line = "\(label) dialogue"
    editor.framing = "\(label) framing"
    editor.light = "\(label) lighting"
    editor.seconds = "17"
    editor.planTitle = "\(label) plan title"
    editor.planLook = "\(label) plan look"
    editor.problem = "\(label) editor problem"
    state.editor = editor
    state.actionProblem = "\(label) action problem"
    state.showAttempts = true
    return editor
}

@MainActor private func expectChecklistDraft(_ ui: UIState, demo: Bool, state: ChecklistViewState,
                                             editor: ChecklistEditor, label: String, problem: String? = nil) {
    let current = ui.checklistState(demo: demo)
    #expect(current === state && current.editor === editor)
    #expect(editor.title == "\(label) shot title" && editor.line == "\(label) dialogue")
    #expect(editor.framing == "\(label) framing" && editor.light == "\(label) lighting" && editor.seconds == "17")
    #expect(editor.planTitle == "\(label) plan title" && editor.planLook == "\(label) plan look")
    #expect(editor.problem == (problem ?? "\(label) editor problem"))
    #expect(current.actionProblem == "\(label) action problem" && current.showAttempts)
}

@Test @MainActor func checklistDraftsAreIsolatedByWindowAndLiveOrDemoMode() {
    let f = ChecklistUIFixture()
    let first = UIState(offline: true, demo: false), second = UIState(offline: true, demo: false)
    let firstLive = first.checklistState(demo: false), firstDemo = first.checklistState(demo: true)
    let secondLive = second.checklistState(demo: false), secondDemo = second.checklistState(demo: true)
    let states = [firstLive, firstDemo, secondLive, secondDemo]
    #expect(Set(states.map { ObjectIdentifier($0) }).count == 4)
    #expect(states.allSatisfy { $0.editor == nil && $0.actionProblem == nil && !$0.showAttempts })

    let context = ShotChecklistActions.Context(director: f.director)
    let liveShot = makeChecklistDraft(firstLive, kind: .shot(UUID()), context: context, label: "First live")
    let demoPlan = makeChecklistDraft(firstDemo, kind: .plan, context: context, label: "First demo")
    let otherShot = makeChecklistDraft(secondLive, kind: .add, context: context, label: "Second live")
    let otherPlan = makeChecklistDraft(secondDemo, kind: .plan, context: context, label: "Second demo")
    expectChecklistDraft(first, demo: false, state: firstLive, editor: liveShot, label: "First live")
    expectChecklistDraft(first, demo: true, state: firstDemo, editor: demoPlan, label: "First demo")
    expectChecklistDraft(second, demo: false, state: secondLive, editor: otherShot, label: "Second live")
    expectChecklistDraft(second, demo: true, state: secondDemo, editor: otherPlan, label: "Second demo")

    // The view supplies the camera's mode to checklistState; setDemo separately
    // changes the window's navigation preferences, not either draft.
    first.setDemo(true)
    #expect(first.checklistState(demo: true) === firstDemo)
    demoPlan.line = "Changed only in rehearsal"
    firstDemo.actionProblem = "Rehearsal only"
    firstDemo.showAttempts = false
    first.setDemo(false)
    expectChecklistDraft(first, demo: false, state: firstLive, editor: liveShot, label: "First live")
    expectChecklistDraft(second, demo: false, state: secondLive, editor: otherShot, label: "Second live")
    expectChecklistDraft(second, demo: true, state: secondDemo, editor: otherPlan, label: "Second demo")
    #expect(first.checklistState(demo: true).editor === demoPlan)
    #expect(demoPlan.line == "Changed only in rehearsal" && firstDemo.actionProblem == "Rehearsal only")
    #expect(!firstDemo.showAttempts)
}

@Test @MainActor func checklistDraftModelSurvivesNavigationVisibilityAndAssistantReview() {
    let f = ChecklistUIFixture(), d = f.director
    let shot = f.installShots()[0]
    let original = d.script, context = ShotChecklistActions.Context(director: d)
    let revision = context.revision
    f.reader.draft = "Separate reader text"
    let ui = UIState(offline: true, demo: false)
    let state = ui.checklistState(demo: false)
    let kinds: [(ChecklistEditor.Kind, String)] = [(.shot(shot.id), "Shot"), (.plan, "Plan"), (.add, "Add")]

    // These are UIState/model transitions; no SwiftUI view is mounted here.
    for (kind, label) in kinds {
        let editor = makeChecklistDraft(state, kind: kind, context: context, label: label)
        #expect(editor.revision == revision)
        #expect(editor.shotID == (label == "Shot" ? shot.id : nil))
        ui.show(.director)
        for section in InspectorSection.allCases {
            ui.section = section // The inspector's segmented picker writes section directly.
            #expect(ui.isShowing(section))
            expectChecklistDraft(ui, demo: false, state: state, editor: editor, label: label)
        }

        ui.show(.director)
        ui.inspector = false
        #expect(!ui.isShowing(.director))
        expectChecklistDraft(ui, demo: false, state: state, editor: editor, label: label)
        ui.openAssistantReview(clients: [])
        #expect(ui.reviewingAssistants && ui.inspector && !ui.shouldMountStudioInspector)
        expectChecklistDraft(ui, demo: false, state: state, editor: editor, label: label)
        ui.closeAssistantReview()
        #expect(!ui.reviewingAssistants && !ui.inspector && ui.section == .director)
        expectChecklistDraft(ui, demo: false, state: state, editor: editor, label: label)

        ui.inspector = true
        ui.openAssistantReview(clients: [])
        #expect(ui.reviewingAssistants && ui.shouldMountStudioInspector)
        expectChecklistDraft(ui, demo: false, state: state, editor: editor, label: label)
        ui.closeAssistantReview()
        #expect(ui.isShowing(.director))
        ui.openAssistantReview(clients: [])
        ui.inspector = false // Explicitly hiding the inspector also dismisses review.
        #expect(!ui.reviewingAssistants && !ui.inspector)
        expectChecklistDraft(ui, demo: false, state: state, editor: editor, label: label)
        ui.inspector = true
        ui.openAssistantReview(clients: [])
        ui.show(.lights) // Deliberate navigation replaces the temporary review.
        #expect(!ui.reviewingAssistants && ui.isShowing(.lights))
        ui.show(.director)
        expectChecklistDraft(ui, demo: false, state: state, editor: editor, label: label)
    }
    #expect(d.script == original && d.scriptRevision == revision && f.reader.draft == "Separate reader text")
    #expect(!d.camera.recording && !d.obs.recording && d.task == nil && f.requests.commands.isEmpty)
}

@Test @MainActor func retainedShotAndPlanDraftsCannotOverwriteANewerRevision() throws {
    let f = ChecklistUIFixture(), d = f.director
    let shot = f.installShots()[0], context = ShotChecklistActions.Context(director: d)
    let revision = context.revision
    f.reader.draft = "Independent reader draft"
    let shotWindow = UIState(offline: true, demo: false), planWindow = UIState(offline: true, demo: false)
    let shotState = shotWindow.checklistState(demo: false), planState = planWindow.checklistState(demo: false)
    let shotEditor = makeChecklistDraft(shotState, kind: .shot(shot.id), context: context, label: "Shot")
    let planEditor = makeChecklistDraft(planState, kind: .plan, context: context, label: "Plan")
    shotWindow.show(.director)
    planWindow.show(.director)
    shotWindow.show(.output)
    planWindow.inspector = false

    try ShotChecklistActions.savePlan(title: "Changed elsewhere", look: "A newer look", expecting: context, director: d)
    let newerPlan = d.script, newerRevision = d.scriptRevision
    #expect(newerRevision != revision)

    // Exercise the same model actions and error storage as the editors, without
    // claiming to press a mounted SwiftUI Save button.
    func captureStale(for editor: ChecklistEditor, _ action: () throws -> Void) {
        do {
            try action()
            Issue.record("A stale checklist draft unexpectedly saved")
        } catch {
            if let planError = error as? ShotPlanError, case .stale = planError {
                editor.problem = ChecklistEditor.problemMessage(for: planError)
            } else {
                Issue.record("Expected a stale revision error, got \(error)")
            }
        }
    }
    captureStale(for: shotEditor) {
        let fields = try ShotChecklistActions.fields(title: shotEditor.title, line: shotEditor.line,
                                                     framing: shotEditor.framing, light: shotEditor.light,
                                                     seconds: shotEditor.seconds)
        try ShotChecklistActions.saveShot(fields, shotID: shotEditor.shotID, expecting: shotEditor.context,
                                          director: d, reader: f.reader)
    }
    captureStale(for: planEditor) {
        try ShotChecklistActions.savePlan(title: planEditor.planTitle, look: planEditor.planLook,
                                          expecting: planEditor.context, director: d)
    }
    shotWindow.show(.director)
    planWindow.openAssistantReview(clients: [])
    planWindow.closeAssistantReview()
    planWindow.inspector = true
    let staleMessage = ChecklistEditor.problemMessage(for: ShotPlanError.stale)
    #expect(staleMessage.contains("Copy") && staleMessage.contains("reopen"))
    expectChecklistDraft(shotWindow, demo: false, state: shotState, editor: shotEditor, label: "Shot", problem: staleMessage)
    expectChecklistDraft(planWindow, demo: false, state: planState, editor: planEditor, label: "Plan", problem: staleMessage)
    #expect(shotEditor.revision == revision && planEditor.revision == revision)
    #expect(d.script == newerPlan && d.scriptRevision == newerRevision && d.shot?.id == shot.id)
    #expect(f.reader.draft == "Independent reader draft" && !d.camera.recording && !d.obs.recording)
    #expect(d.task == nil && f.requests.commands.isEmpty)
}

@Test @MainActor func checklistHistoryDescribesLocalOBSSectionsAndIncompleteHistory() throws {
    #expect(ShotChecklistText.outcome(.marked) == "Timed section ended · app history only")
    #expect(!ShotChecklistText.outcome(.marked).contains("marked in OBS"))
    #expect(ShotChecklistText.noAppTrackedAttempts == "No app-tracked attempts yet.")
    #expect(ShotChecklistText.bodyStartedHistoryNote ==
            "External recordings are logged only when the app observes a transition from idle. Short takes, reconnects and recordings already running when connected may be missed.")

    func record(_ destination: RecordingRoute.Destination, offset: Int?) throws -> TakeRecord {
        let camera = UUID(), recorder = UUID(), start = Date(timeIntervalSince1970: 100)
        let idle = RecordingRoute(destination: destination, camera: camera, recorder: recorder, format: "", since: nil)
        let rolling = RecordingRoute(destination: destination, camera: camera, recorder: recorder, format: "", since: start)
        var take = TakeCoordinator(route: idle, owner: .timed, shotID: nil, title: "Synthetic")
        _ = try take.arm(current: idle, cancelled: false)
        try take.confirm(rolling, at: start, offset: offset)
        return take.record
    }

    let missing = try record(.obs, offset: nil)
    let zero = try record(.obs, offset: 0)
    let later = try record(.obs, offset: 37)
    let card = try record(.card, offset: 37)
    #expect(missing.offset == nil && ShotChecklistText.obsStartOffset(missing) == nil)
    #expect(ShotChecklistText.obsStartOffset(zero) ==
            "Approximate start offset from app history: 0s · may be stale; not an OBS marker")
    #expect(ShotChecklistText.obsStartOffset(later) ==
            "Approximate start offset from app history: 37s · may be stale; not an OBS marker")
    #expect(card.offset == 37 && ShotChecklistText.obsStartOffset(card) == nil)
}

@Test @MainActor func checklistRowsKeepEveryShotAndSpeakTheVisibleStatus() throws {
    let f = ChecklistUIFixture(), d = f.director
    f.installShots(10)
    let longTitle = String(repeating: "A long title ", count: 12)
    d.script?.shots[0].title = longTitle
    d.script?.shots[1].takes = 1
    d.script?.shots[2].takes = 2
    d.script?.shots[2].good = true
    d.shotIndex = 2

    let rows = ShotChecklistRowState.rows(for: d)
    #expect(rows.count == 10)
    #expect(rows.map(\.index) == Array(0..<10))
    #expect(rows[0].title == longTitle && rows[0].accessibilityLabel.contains(longTitle))
    #expect(rows[0].status == "Not done" && rows[0].attemptCount == "0 attempts")
    #expect(rows[1].attemptCount == "1 attempt")
    #expect(rows[2].selected && rows[2].status == "Done" && rows[2].attemptCount == "2 attempts")
    #expect(rows[2].accessibilityLabel.contains("Done") && rows[2].accessibilityLabel.contains("2 attempts"))
    #expect(rows.dropFirst(3).allSatisfy { !$0.selected })
    #expect(f.requests.commands.isEmpty)
}

@Test @MainActor func prompterSourceDefaultsToShotsWithoutDiscardingAnExplicitDraftChoice() {
    #expect(!PrompterPanel.readsDraft(selection: nil, hasShot: true))
    #expect(PrompterPanel.readsDraft(selection: nil, hasShot: false))
    #expect(PrompterPanel.readsDraft(selection: true, hasShot: true))
    #expect(!PrompterPanel.readsDraft(selection: false, hasShot: false))
}

@Test @MainActor func checklistEditorUsesAtomicCreationAndPreservesIdentityAndProgress() throws {
    let f = ChecklistUIFixture(), d = f.director, reader = f.reader
    defer { reader.end() }
    let emptyContext = ShotChecklistActions.Context(director: d)
    #expect(throws: CameraError.self) {
        try ShotChecklistActions.fields(title: "  ", line: "", framing: "", light: "", seconds: "5")
    }
    #expect(throws: CameraError.self) {
        try ShotChecklistActions.fields(title: "Opening", line: "", framing: "", light: "", seconds: "1.5")
    }
    let invalid = try ShotChecklistActions.fields(title: "Opening", line: "", framing: "", light: "", seconds: "0")
    #expect(throws: (any Error).self) {
        try ShotChecklistActions.saveShot(invalid, shotID: nil, expecting: emptyContext, director: d, reader: reader)
    }
    #expect(d.script == nil && d.scriptRevision == emptyContext.revision)

    let first = try ShotChecklistActions.fields(title: "Opening", line: "Welcome to the studio", framing: "", light: "", seconds: "8")
    let id = try ShotChecklistActions.saveShot(first, shotID: nil, expecting: emptyContext, director: d, reader: reader)
    #expect(d.script?.shots.count == 1 && d.shot?.id == id)
    d.script?.shots[0].takes = 3 // Existing legacy progress, not an invented journal.
    let stale = ShotChecklistActions.Context(director: d)
    try d.setShotDone(true, shotID: id)
    let beforeRejectedEdit = d.script
    let updated = try ShotChecklistActions.fields(title: "Revised", line: "New spoken lines", framing: "Close", light: "Soft", seconds: "9")
    #expect(throws: (any Error).self) {
        try ShotChecklistActions.saveShot(updated, shotID: id, expecting: stale, director: d, reader: reader)
    }
    #expect(d.script == beforeRejectedEdit)

    reader.choose(.window)
    reader.draft = "My separate script"
    reader.startShots()
    try ShotChecklistActions.saveShot(updated, shotID: id, expecting: .init(director: d), director: d, reader: reader)
    #expect(d.shot?.id == id && d.shot?.good == true && d.shot?.takes == 3)
    #expect(reader.frame?.words == ["New", "spoken", "lines"] && reader.draft == "My separate script")
    let second = try ShotChecklistActions.fields(title: "Cutaway", line: "", framing: "", light: "", seconds: "4")
    let secondID = try ShotChecklistActions.saveShot(second, shotID: nil, expecting: .init(director: d), director: d, reader: reader)
    #expect(d.script?.shots.first?.id == id && d.script?.shots.first?.good == true)
    #expect(d.shot?.id == secondID && reader.frame?.kind == "silent")
    #expect(reader.draft == "My separate script" && f.requests.commands.isEmpty)

    let duringCountdown = d.script
    d.countdown = 2
    #expect(throws: (any Error).self) {
        try ShotChecklistActions.saveShot(updated, shotID: id, expecting: .init(director: d), director: d, reader: reader)
    }
    #expect(d.script == duringCountdown)
}

@Test @MainActor func continuousOBSChecklistActionsKeepRecordingAndRejectStaleInput() throws {
    let f = ChecklistUIFixture(), d = f.director, reader = f.reader
    let shots = f.installShots()
    defer { reader.end() }
    let idle = RecordingRoute(destination: .obs, camera: d.camera.sessionID, recorder: d.obs.sessionID,
                              format: d.obs.format.rawValue, since: nil)
    var manual = TakeCoordinator(route: idle, owner: .manual, shotID: shots[0].id, title: shots[0].title)
    _ = try manual.arm(current: idle, cancelled: false)
    d.obs.state = .ready
    d.obs.recording = true
    let start = try #require(d.obs.recordingSince)
    let rolling = RecordingRoute(destination: .obs, camera: d.camera.sessionID, recorder: d.obs.sessionID,
                                 format: d.obs.format.rawValue, since: start)
    try manual.confirm(rolling, at: start, offset: 0)
    d.manualTake = manual
    reader.draft = "Private independent draft"
    reader.choose(.window)
    reader.startShots()
    reader.pause()
    reader.step(1)
    try #require(reader.frame?.index == 1)
    #expect(d.canChangeShot && d.shotScrollStart != nil)

    try ShotChecklistActions.retake(expectedShotID: shots[0].id, expecting: .init(director: d), director: d, reader: reader)
    #expect(reader.frame?.index == 0 && reader.frame?.paused == true)
    #expect(d.shot?.id == shots[0].id && d.shotScrollStart == nil)
    #expect(d.manualTakeWithMarkers == nil && d.obs.recording && d.obs.recordingSince == start)
    try ShotChecklistActions.doneAndNext(expectedShotID: shots[0].id, expecting: .init(director: d), director: d, reader: reader)
    #expect(d.script?.shots[0].good == true && d.shot?.id == shots[1].id)
    #expect(reader.frame?.words == ["Words", "for", "shot", "2"] && d.obs.recording)
    try ShotChecklistActions.select(shots[0].id, expecting: .init(director: d), director: d, reader: reader)
    try d.setShotDone(false, shotID: shots[0].id)
    #expect(d.shot?.id == shots[0].id && d.shot?.good == false && d.obs.recording)

    reader.step(1)
    let held = reader.frame
    d.countdown = 3
    #expect(!d.canChangeShot)
    #expect(throws: (any Error).self) {
        try ShotChecklistActions.retake(expectedShotID: shots[0].id, expecting: .init(director: d), director: d, reader: reader)
    }
    #expect(throws: (any Error).self) { try ShotChecklistActions.select(shots[1].id, expecting: .init(director: d), director: d, reader: reader) }
    #expect(throws: (any Error).self) {
        try ShotChecklistActions.doneAndNext(expectedShotID: shots[0].id, expecting: .init(director: d), director: d, reader: reader)
    }
    #expect(reader.frame == held && d.shot?.id == shots[0].id && d.obs.recording)
    d.countdown = nil
    var section = TakeCoordinator(route: rolling, owner: .timed, shotID: shots[0].id, title: shots[0].title)
    _ = try section.arm(current: rolling, cancelled: false)
    try section.confirm(rolling, at: start.addingTimeInterval(10), offset: 10)
    d.runningTake = section
    #expect(!d.canChangeShot)
    #expect(throws: (any Error).self) {
        try ShotChecklistActions.retake(expectedShotID: shots[0].id, expecting: .init(director: d), director: d, reader: reader)
    }
    d.runningTake = nil
    d.obs.recordingUnknown = true
    #expect(!d.canChangeShot)
    #expect(throws: (any Error).self) { try ShotChecklistActions.select(shots[1].id, expecting: .init(director: d), director: d, reader: reader) }
    #expect(reader.frame == held && d.obs.recording && d.obs.recordingSince == start)
    #expect(reader.draft == "Private independent draft" && d.task == nil && f.requests.commands.isEmpty)
}

@Test @MainActor func retakeNeverRestartsTheStandaloneReader() throws {
    let f = ChecklistUIFixture(), d = f.director, reader = f.reader
    let shots = f.installShots()
    defer { reader.end() }
    reader.draft = "Keep these separate words"
    reader.choose(.window)
    reader.start()
    reader.step(2)
    let before = reader.frame
    try ShotChecklistActions.retake(expectedShotID: shots[0].id, expecting: .init(director: d), director: d, reader: reader)
    #expect(reader.frame == before && reader.draft == "Keep these separate words")
    #expect(!reader.followsShots && !d.camera.recording && !d.obs.recording && f.requests.commands.isEmpty)
}

@Test @MainActor func queuedChecklistActionsCannotAdvanceOrResetANewerShot() throws {
    let f = ChecklistUIFixture(), d = f.director, reader = f.reader
    let shots = f.installShots()
    defer { reader.end() }
    reader.draft = "Separate draft stays here"
    reader.choose(.window)
    reader.startShots()
    reader.step(1)

    let retakeRevision = ShotChecklistActions.Context(director: d)
    try ShotChecklistActions.retake(expectedShotID: shots[0].id, expecting: retakeRevision, director: d, reader: reader)
    #expect(reader.frame?.index == 0)
    reader.step(1)
    let afterRetake = reader.frame
    #expect(throws: (any Error).self) {
        try ShotChecklistActions.retake(expectedShotID: shots[0].id, expecting: retakeRevision, director: d, reader: reader)
    }
    #expect(reader.frame == afterRetake && d.shot?.id == shots[0].id)

    let doneRevision = ShotChecklistActions.Context(director: d)
    try ShotChecklistActions.doneAndNext(expectedShotID: shots[0].id, expecting: doneRevision, director: d, reader: reader)
    #expect(d.shot?.id == shots[1].id && d.script?.shots[0].good == true)
    reader.step(1)
    let nextFrame = reader.frame
    #expect(throws: (any Error).self) {
        try ShotChecklistActions.doneAndNext(expectedShotID: shots[0].id, expecting: doneRevision, director: d, reader: reader)
    }
    #expect(d.shot?.id == shots[1].id && d.script?.shots[1].good == false && reader.frame == nextFrame)
    #expect(throws: (any Error).self) {
        try ShotChecklistActions.retake(expectedShotID: shots[0].id, expecting: .init(director: d), director: d, reader: reader)
    }
    #expect(reader.frame == nextFrame && reader.draft == "Separate draft stays here")
    #expect(!d.obs.recording && !d.camera.recording && f.requests.commands.isEmpty)
}

@Test @MainActor func queuedClearDoneMustNotChangeANewerPlan() throws {
    let f = ChecklistUIFixture(), d = f.director
    let shot = f.installShots()[0]
    try d.setShotDone(true, shotID: shot.id)
    let context = ShotChecklistActions.Context(director: d)
    // Use the same rendered-context action as the row button, then change the plan.
    let queuedClear = { try ShotChecklistActions.setDone(false, shotID: shot.id, expecting: context, director: d) }
    try d.editScript(title: "Newer plan title", look: "", expecting: d.scriptRevision)
    let newer = d.script
    do {
        try queuedClear()
        Issue.record("A queued clear changed a newer plan")
    } catch let error as ShotPlanError {
        if case .stale = error {} else { Issue.record("Expected stale plan, got \(error)") }
    }
    #expect(d.script == newer && d.script?.shots[0].good == true)
    #expect(!d.camera.recording && !d.obs.recording && f.requests.commands.isEmpty)
}

@Test @MainActor func queuedChecklistActionsRejectPlanAndSelectionRoundTrips() throws {
    let f = ChecklistUIFixture(), d = f.director, reader = f.reader
    let shots = f.installShots()
    defer { reader.end() }
    try d.setShotDone(true, shotID: shots[1].id)
    let route = RecordingRoute(destination: .card, camera: d.camera.sessionID, recorder: d.camera.sessionID,
                               format: "", since: nil)
    var take = TakeCoordinator(route: route, owner: .manual, shotID: shots[0].id, title: shots[0].title)
    take.uncertain()
    d.historyStore.record(take.record, persist: false)
    d.publishShotHistory()
    reader.draft = "Independent draft"
    reader.choose(.window)
    reader.startShots()
    reader.pause()
    reader.step(1)

    // Model actions only: the same closures are used by the checklist and
    // picker, but no SwiftUI view is mounted in this test.
    func rejectOldActions(_ context: ShotChecklistActions.Context, phase: String) throws {
        let plan = d.script, index = d.shotIndex, revision = d.scriptRevision, frame = reader.frame, history = d.shotHistory
        let fields = ShotFields(title: "Queued edit", line: "Queued words", framing: "", light: "", seconds: 8)
        let actions: [(String, () throws -> Void)] = [
            ("open editor", { try ShotChecklistActions.requireCurrent(context, director: d) }),
            ("select", { try ShotChecklistActions.select(shots[1].id, expecting: context, director: d, reader: reader) }),
            ("mark", { try ShotChecklistActions.setDone(true, shotID: shots[0].id, expecting: context, director: d) }),
            ("clear", { try ShotChecklistActions.setDone(false, shotID: shots[1].id, expecting: context, director: d) }),
            ("flag", { try ShotChecklistActions.setFlag(true, takeID: take.record.id, director: d, expecting: context) }),
            ("done and next", { try ShotChecklistActions.doneAndNext(expectedShotID: shots[0].id, expecting: context, director: d, reader: reader) }),
            ("retake", { try ShotChecklistActions.retake(expectedShotID: shots[0].id, expecting: context, director: d, reader: reader) }),
            ("save shot", { _ = try ShotChecklistActions.saveShot(fields, shotID: shots[0].id, expecting: context, director: d, reader: reader) }),
            ("add shot", { _ = try ShotChecklistActions.saveShot(fields, shotID: nil, expecting: context, director: d, reader: reader) }),
            ("save plan", { try ShotChecklistActions.savePlan(title: "Queued plan", look: "", expecting: context, director: d) })
        ]
        for (name, action) in actions {
            do {
                try action()
                Issue.record("\(phase): queued \(name) unexpectedly succeeded")
            } catch let error as ShotPlanError {
                if case .stale = error {} else { Issue.record("\(phase): \(name) returned \(error), not stale") }
            } catch {
                Issue.record("\(phase): \(name) returned unexpected error \(error)")
            }
            #expect(d.script == plan && d.shotIndex == index && d.scriptRevision == revision)
            #expect(d.shotHistory == history && !d.historyStore.flagWritePending)
            #expect(reader.frame == frame && reader.draft == "Independent draft")
        }
    }

    let beforeEdit = ShotChecklistActions.Context(director: d)
    try d.editScript(title: "Temporary title", look: "", expecting: d.scriptRevision)
    try d.editScript(title: "Checklist", look: "", expecting: d.scriptRevision)
    #expect(d.script?.title == "Checklist" && d.shot?.id == shots[0].id)
    #expect(beforeEdit.revision != d.scriptRevision)
    try rejectOldActions(beforeEdit, phase: "edit and revert")

    let beforeSelection = ShotChecklistActions.Context(director: d)
    try d.selectShot(id: shots[1].id)
    reader.syncShot()
    try d.selectShot(id: shots[0].id)
    reader.syncShot()
    reader.step(1)
    #expect(d.shot?.id == shots[0].id && beforeSelection.revision != d.scriptRevision)
    try rejectOldActions(beforeSelection, phase: "select and return")
    #expect(!d.camera.recording && !d.obs.recording && f.requests.commands.isEmpty)
}

@Test @MainActor func checklistContextsRejectCameraModeAndSessionChanges() async throws {
    let suite = "ShotChecklistUI.ContextMode.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    let directory = TestScratch.parent.appendingPathComponent("ChecklistContext-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let frames = FrameStore()
    let camera = Camera(frames: frames, phones: BlackmagicPhones(defaults: defaults, makeChannel: { nil }))
    camera.wantsLiveView = false
    let requests = ChecklistRequestProbe()
    let obs = OBS { name, _ in
        requests.commands.append(name)
        throw CameraError("Unexpected OBS request in checklist context test")
    }
    let d = Director(camera: camera, frames: frames, obs: obs, defaults: defaults, directory: directory)
    let speech = PrompterSpeech { _, _, _ in throw PrompterSpeechError("Unexpected microphone use") }
    let web = PrompterWeb(address: { Issue.record("Unexpected browser startup"); return nil })
    let reader = PrompterSession(director: d, directory: nil, speech: speech, web: web)
    defer {
        reader.end()
        d.observationMonitor?.cancel()
        camera.shutdown()
        defaults.removePersistentDomain(forName: suite)
        if d.historyStore.isIdleForTests { try? FileManager.default.removeItem(at: directory) }
    }
    let shots = [Shot(title: "First", line: "First synthetic words", framing: "", light: "", seconds: 8),
                 Shot(title: "Second", line: "Second synthetic words", framing: "", light: "", seconds: 8)]
    d.script = Script(title: "Live plan", look: "", shots: shots)
    let livePlan = d.script
    let scriptFile = directory.appendingPathComponent("script.json")
    let originalBytes = try Data(contentsOf: scriptFile)
    let route = RecordingRoute(destination: .card, camera: camera.sessionID, recorder: camera.sessionID,
                               format: "", since: nil)
    var take = TakeCoordinator(route: route, owner: .manual, shotID: shots[0].id, title: shots[0].title)
    take.uncertain()
    d.historyStore.record(take.record, persist: false)
    d.publishShotHistory()
    reader.draft = "Independent draft"
    reader.choose(.window)
    reader.startShots()
    reader.pause()
    reader.step(1)

    func rejectOldActions(_ context: ShotChecklistActions.Context, phase: String) throws {
        let plan = d.script, index = d.shotIndex, revision = d.scriptRevision, frame = reader.frame, history = d.shotHistory
        let fields = ShotFields(title: "Queued shot", line: "Queued words", framing: "", light: "", seconds: 8)
        let actions: [(String, () throws -> Void)] = [
            ("open editor", { try ShotChecklistActions.requireCurrent(context, director: d) }),
            ("select", { try ShotChecklistActions.select(shots[1].id, expecting: context, director: d, reader: reader) }),
            ("mark", { try ShotChecklistActions.setDone(true, shotID: shots[0].id, expecting: context, director: d) }),
            ("clear", { try ShotChecklistActions.setDone(false, shotID: shots[0].id, expecting: context, director: d) }),
            ("flag", { try ShotChecklistActions.setFlag(true, takeID: take.record.id, director: d, expecting: context) }),
            ("done and next", { try ShotChecklistActions.doneAndNext(expectedShotID: shots[0].id, expecting: context, director: d, reader: reader) }),
            ("retake", { try ShotChecklistActions.retake(expectedShotID: shots[0].id, expecting: context, director: d, reader: reader) }),
            ("save shot", { _ = try ShotChecklistActions.saveShot(fields, shotID: shots[0].id, expecting: context, director: d, reader: reader) }),
            ("add shot", { _ = try ShotChecklistActions.saveShot(fields, shotID: nil, expecting: context, director: d, reader: reader) }),
            ("save plan", { try ShotChecklistActions.savePlan(title: "Queued plan", look: "", expecting: context, director: d) })
        ]
        for (name, action) in actions {
            do {
                try action()
                Issue.record("\(phase): queued \(name) unexpectedly succeeded")
            } catch is CameraError {
            } catch {
                Issue.record("\(phase): \(name) returned unexpected error \(error)")
            }
            #expect(d.script == plan && d.shotIndex == index && d.scriptRevision == revision)
            #expect(d.shotHistory == history && !d.historyStore.flagWritePending)
            #expect(reader.frame == frame && reader.draft == "Independent draft")
            #expect(try Data(contentsOf: scriptFile) == originalBytes)
        }
    }

    // No demo mutation: the plan revision alone does not record either mode switch.
    let liveContext = ShotChecklistActions.Context(director: d)
    camera.startDemo()
    try #require(camera.demo && d.scriptRevision == liveContext.revision)
    try rejectOldActions(liveContext, phase: "live to demo")
    let demoContext = ShotChecklistActions.Context(director: d)
    camera.shutdown()
    try #require(!camera.demo && !d.restoreDemoIfNeeded())
    #expect(d.scriptRevision == demoContext.revision)
    try rejectOldActions(demoContext, phase: "demo to live without edits")

    // A fresh connection generation is also a different context, even if the
    // camera stays disconnected and the mode and plan are unchanged.
    let sameMode = ShotChecklistActions.Context(director: d)
    let state = ChecklistViewState()
    let draft = makeChecklistDraft(state, kind: .plan, context: sameMode, label: "Retained")
    camera.shutdown()
    try #require(!camera.demo && camera.sessionID != sameMode.camera.cameraSession)
    try rejectOldActions(sameMode, phase: "new disconnected session")
    do {
        try ShotChecklistActions.savePlan(title: draft.planTitle, look: draft.planLook,
                                          expecting: draft.context, director: d)
        Issue.record("An editor from an earlier camera session unexpectedly saved")
    } catch {
        draft.problem = ChecklistEditor.problemMessage(for: error)
    }
    #expect(state.editor === draft && draft.planTitle == "Retained plan title")
    #expect(draft.problem?.contains("copy") == true && draft.problem?.contains("reopening") == true)
    #expect(try Data(contentsOf: scriptFile) == originalBytes)

    // After a temporary demo edit, a freshly captured apparently-live action
    // must itself be rejected while the saved live snapshot is restored.
    camera.startDemo()
    try #require(camera.demo)
    try ShotChecklistActions.setDone(true, shotID: shots[0].id, expecting: .init(director: d), director: d)
    #expect(d.script?.shots[0].good == true)
    #expect(try Data(contentsOf: scriptFile) == originalBytes)
    camera.shutdown()
    try #require(!camera.demo)
    let apparentlyLive = ShotChecklistActions.Context(director: d)
    #expect(throws: CameraError.self) {
        try ShotChecklistActions.setDone(false, shotID: shots[0].id, expecting: apparentlyLive, director: d)
    }
    #expect(d.script == livePlan && d.script?.shots[0].good == false)
    #expect(d.scriptRevision != apparentlyLive.revision)
    #expect(try Data(contentsOf: scriptFile) == originalBytes)
    #expect(!d.camera.recording && !d.obs.recording && requests.commands.isEmpty)
    await camera.finish()
}

@Test @MainActor func enclosingOBSRecordingStaysVisibleWithoutBeingNumberedAsAnotherAttempt() throws {
    let f = ChecklistUIFixture(), d = f.director
    let shot = f.installShots()[0]
    d.obs.state = .ready
    let idle = RecordingRoute(destination: .obs, camera: d.camera.sessionID, recorder: d.obs.sessionID,
                              format: d.obs.format.rawValue, since: nil)
    var parent = TakeCoordinator(route: idle, owner: .manual, shotID: shot.id, title: shot.title)
    _ = try parent.arm(current: idle, cancelled: false)
    d.obs.recording = true
    let start = try #require(d.obs.recordingSince)
    let rolling = RecordingRoute(destination: .obs, camera: d.camera.sessionID, recorder: d.obs.sessionID,
                                 format: d.obs.format.rawValue, since: start)
    try parent.confirm(rolling, at: start, offset: 0)
    d.manualTake = parent
    d.recordAttempt(parent.record)

    var section = TakeCoordinator(route: rolling, owner: .timed, shotID: shot.id, title: shot.title,
                                  parentTakeID: parent.record.id)
    _ = try section.arm(current: rolling, cancelled: false)
    try section.confirm(rolling, at: start.addingTimeInterval(1), offset: 1)
    d.recordAttempt(section.record)
    let beforeMark = ShotChecklistHistoryRow.rows(d.attempts(for: shot.id), legacy: 0)
    #expect(beforeMark.map(\.name) == ["Attempt 1", "Attempt 2"])
    #expect(d.takeCount(for: shot.id) == 2)

    _ = try section.requestStop(rolling, at: start.addingTimeInterval(9))
    d.recordAttempt(section.record)
    let history = ShotChecklistHistoryRow.rows(d.attempts(for: shot.id), legacy: 0)
    #expect(history.count == 2 && d.takeCount(for: shot.id) == 1)
    let parentRow = try #require(history.first { $0.id == parent.record.id })
    let sectionRow = try #require(history.first { $0.id == section.record.id })
    #expect(!parentRow.attempt.countsAsAttempt && parentRow.name == "Enclosing OBS recording")
    #expect(sectionRow.attempt.countsAsAttempt && sectionRow.name == "Attempt 1")
    let legacyHistory = ShotChecklistHistoryRow.rows(d.attempts(for: shot.id), legacy: 2)
    #expect(legacyHistory.first { $0.id == parent.record.id }?.name == "Enclosing OBS recording")
    #expect(legacyHistory.first { $0.id == section.record.id }?.name == "Logged attempt 1")
    var uncertain = TakeCoordinator(route: rolling, owner: .timed, shotID: shot.id, title: shot.title,
                                    parentTakeID: parent.record.id)
    uncertain.uncertain()
    d.recordAttempt(uncertain.record)
    let numbered = ShotChecklistHistoryRow.rows(d.attempts(for: shot.id), legacy: 0)
        .filter { $0.attempt.countsAsAttempt }
    #expect(numbered.map(\.name) == ["Attempt 1", "Attempt 2"])
    #expect(ShotChecklistRowState.rows(for: d)[0].attemptCount == "2 attempts")
    try ShotChecklistActions.setFlag(true, takeID: parent.record.id, director: d,
                                     expecting: .init(director: d))
    #expect(d.attempts(for: shot.id).first { $0.id == parent.record.id }?.flagged == true)
    #expect(d.obs.recording && d.obs.recordingSince == start && f.requests.commands.isEmpty)
}

@Test @MainActor func historyPresentsUnknownAndFlagsWithoutChangingRecorderOrLogs() throws {
    let f = ChecklistUIFixture(), d = f.director
    let shots = f.installShots()
    d.script?.shots[0].takes = 2
    let route = RecordingRoute(destination: .obs, camera: d.camera.sessionID, recorder: d.obs.sessionID,
                               format: d.obs.format.rawValue, since: Date(timeIntervalSince1970: 100))
    var unknown = TakeCoordinator(route: route, owner: .timed, shotID: shots[0].id, title: shots[0].title)
    unknown.uncertain()
    d.historyStore.record(unknown.record, persist: false)
    var marked = TakeCoordinator(route: route, owner: .timed, shotID: shots[0].id, title: shots[0].title)
    _ = try marked.arm(current: route, cancelled: false)
    try marked.confirm(route, at: Date(timeIntervalSince1970: 110), offset: 10)
    _ = try marked.requestStop(route, at: Date(timeIntervalSince1970: 120))
    d.historyStore.record(marked.record, persist: false)
    d.publishShotHistory()
    #expect(d.legacyUnloggedTakeCount(for: shots[0].id) == 1)
    #expect(ShotChecklistRowState.rows(for: d)[0].attemptCount == "Attempt count uncertain")
    #expect(ShotChecklistText.outcome(.unknown).contains("unknown"))
    #expect(ShotChecklistText.outcome(.interrupted) == "Interrupted")
    #expect(ShotChecklistText.outcome(.marked) == "Timed section ended · app history only")
    d.obs.state = .ready
    d.obs.recording = true
    let recordingStart = d.obs.recordingSince
    let context = ShotChecklistActions.Context(director: d)
    try ShotChecklistActions.setFlag(true, takeID: unknown.record.id, director: d, expecting: context)
    #expect(d.attempts(for: shots[0].id).first { $0.id == unknown.record.id }?.flagged == true)
    #expect(throws: CameraError.self) {
        try ShotChecklistActions.setFlag(true, takeID: unknown.record.id, director: d, expecting: context)
    }
    d.countdown = 1
    #expect(throws: CameraError.self) {
        try ShotChecklistActions.setFlag(false, takeID: unknown.record.id, director: d, expecting: context)
    }
    #expect(d.attempts(for: shots[0].id).first { $0.id == unknown.record.id }?.flagged == true)
    d.countdown = nil
    try ShotChecklistActions.setFlag(false, takeID: unknown.record.id, director: d, expecting: context)
    #expect(d.attempts(for: shots[0].id).first { $0.id == unknown.record.id }?.flagged == false)
    #expect(d.obs.recording && d.obs.recordingSince == recordingStart && f.requests.commands.isEmpty)
}

@Test @MainActor func queuedFlagCannotChangeHistoryAfterTheSelectedShotChanges() throws {
    let f = ChecklistUIFixture(), d = f.director
    let shots = f.installShots()
    let route = RecordingRoute(destination: .card, camera: d.camera.sessionID, recorder: d.camera.sessionID,
                               format: "", since: nil)
    var take = TakeCoordinator(route: route, owner: .manual, shotID: shots[0].id, title: shots[0].title)
    take.uncertain()
    d.historyStore.record(take.record, persist: false)
    d.publishShotHistory()
    let context = ShotChecklistActions.Context(director: d)
    try d.selectShot(id: shots[1].id)
    #expect(throws: ShotPlanError.self) {
        try ShotChecklistActions.setFlag(true, takeID: take.record.id, director: d, expecting: context)
    }
    #expect(d.shotHistory.first?.flagged == false && d.shot?.id == shots[1].id)
    try d.selectShot(id: shots[0].id)
    #expect(throws: ShotPlanError.self) {
        try ShotChecklistActions.setFlag(true, takeID: take.record.id, director: d, expecting: context)
    }
    #expect(d.shotHistory.first?.flagged == false && d.shot?.id == shots[0].id)
    try ShotChecklistActions.setFlag(true, takeID: take.record.id, director: d, expecting: .init(director: d))
    #expect(d.shotHistory.first?.flagged == true)
    #expect(!d.camera.recording && !d.obs.recording && f.requests.commands.isEmpty)
}

@Test @MainActor func flagRowRejectsStaleCameraModesAndRestoresLiveHistoryBeforeActing() async throws {
    let suite = "ShotChecklistUI.FlagMode.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    let directory = TestScratch.parent.appendingPathComponent("FlagMode-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let frames = FrameStore()
    let camera = Camera(frames: frames, phones: BlackmagicPhones(defaults: defaults, makeChannel: { nil }))
    camera.wantsLiveView = false
    let obs = OBS { _, _ in throw CameraError("Unexpected OBS request in flag mode test") }
    let d = Director(camera: camera, frames: frames, obs: obs, defaults: defaults, directory: directory)
    defer {
        d.observationMonitor?.cancel()
        camera.shutdown()
        defaults.removePersistentDomain(forName: suite)
        if d.historyStore.isIdleForTests { try? FileManager.default.removeItem(at: directory) }
    }
    let route = RecordingRoute(destination: .card, camera: camera.sessionID, recorder: camera.sessionID,
                               format: "", since: nil)
    var take = TakeCoordinator(route: route, owner: .manual, shotID: UUID(), title: "Synthetic")
    take.uncertain()
    d.historyStore.record(take.record, persist: false)
    d.publishShotHistory()
    let liveContext = ShotChecklistActions.Context(director: d)

    camera.startDemo()
    try #require(camera.demo)
    #expect(throws: CameraError.self) {
        try ShotChecklistActions.setFlag(true, takeID: take.record.id, director: d, expecting: liveContext)
    }
    let demoContext = ShotChecklistActions.Context(director: d)
    try ShotChecklistActions.setFlag(true, takeID: take.record.id, director: d, expecting: demoContext)
    #expect(d.shotHistory.first?.flagged == true)
    camera.shutdown() // Only the unconnected in-memory demo was started.
    try #require(!camera.demo)

    // Even a freshly rendered context can still refer to the old demo rows
    // until Director restores its saved live snapshot. Discard that click.
    let apparentlyLive = ShotChecklistActions.Context(director: d)
    #expect(throws: CameraError.self) {
        try ShotChecklistActions.setFlag(false, takeID: take.record.id, director: d, expecting: apparentlyLive)
    }
    #expect(d.shotHistory.first?.flagged == false && !d.historyStore.flagWritePending)
    #expect(throws: CameraError.self) {
        try ShotChecklistActions.setFlag(true, takeID: take.record.id, director: d, expecting: demoContext)
    }
    let flagFile = directory.appendingPathComponent("take-flags.v1.json")
    #expect(!FileManager.default.fileExists(atPath: flagFile.path))
    try ShotChecklistActions.setFlag(true, takeID: take.record.id, director: d,
                                     expecting: .init(director: d))
    await d.historyStore.waitForFlagWrites()
    #expect(d.shotHistory.first?.flagged == true && FileManager.default.fileExists(atPath: flagFile.path))
}

@Test @MainActor func ambiguousLegacyOBSCountIsNotPresentedAsExactOrNumberedAttempts() throws {
    let f = ChecklistUIFixture(), d = f.director
    let shot = f.installShots()[0]
    d.script?.shots[0].takes = 3
    let parentID = UUID(), sectionID = UUID()
    let parentJSON = Data("{\"id\":\"\(parentID)\",\"shotID\":\"\(shot.id)\",\"title\":\"Old\",\"owner\":\"manual\",\"destination\":\"obs\",\"outcome\":\"stopped\",\"started\":100,\"ended\":200}".utf8)
    let sectionJSON = Data("{\"id\":\"\(sectionID)\",\"shotID\":\"\(shot.id)\",\"title\":\"Old\",\"owner\":\"timed\",\"destination\":\"obs\",\"outcome\":\"marked\",\"started\":120,\"ended\":130}".utf8)
    for bytes in [parentJSON, sectionJSON] {
        let record = try JSONDecoder().decode(TakeRecord.self, from: bytes)
        #expect(record.created == nil && record.parentTakeID == nil)
        d.historyStore.record(record, persist: false)
    }
    d.publishShotHistory()
    let row = ShotChecklistRowState.rows(for: d)[0]
    #expect(row.countUncertain && row.attemptCount == "Attempt count uncertain")
    #expect(row.accessibilityLabel.contains("Attempt count uncertain"))
    #expect(!row.accessibilityLabel.contains("3 attempts"))
    let history = ShotChecklistHistoryRow.rows(d.attempts(for: shot.id),
                                                legacy: d.legacyUnloggedTakeCount(for: shot.id),
                                                countUncertain: row.countUncertain)
    #expect(history.map(\.name) == ["History record 1", "History record 2"])
    #expect(history.allSatisfy { $0.attempt.countsAsAttempt && $0.attempt.record.parentTakeID == nil })
    #expect(ShotChecklistText.legacyOBSCountNote.contains("another shot"))
    #expect(ShotChecklistText.attemptSource(history[0].attempt, simulatedOnly: true,
                                             cameraDemo: false, demoAttemptIDs: []) == "Simulated · No video saved")
    #expect(f.requests.commands.isEmpty)
}

@Test @MainActor func demoHistoryLabelsOnlySimulatedAttemptsAndRestoresLiveState() async throws {
    let suite = "ShotChecklistUI.Demo.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    let directory = TestScratch.parent.appendingPathComponent(UUID().uuidString)
    let frames = FrameStore()
    let camera = Camera(frames: frames)
    camera.wantsLiveView = false
    let d = Director(camera: camera, frames: frames, defaults: defaults, directory: directory)
    defer {
        defaults.removePersistentDomain(forName: suite)
        if d.historyStore.isIdleForTests { try? FileManager.default.removeItem(at: directory) }
    }
    let shot = Shot(title: "Live shot", line: "", framing: "", light: "", seconds: 3)
    d.script = Script(title: "Saved plan", look: "", shots: [shot])
    let route = RecordingRoute(destination: .card, camera: camera.sessionID, recorder: camera.sessionID,
                               format: "", since: nil)
    var live = TakeCoordinator(route: route, owner: .manual, shotID: shot.id, title: shot.title)
    live.uncertain()
    d.recordAttempt(live.record)
    await d.historyStore.waitForWrites()
    let liveLog = directory.appendingPathComponent("Takes/\(live.record.id.uuidString).json")
    let originalBytes = try Data(contentsOf: liveLog)

    camera.startDemo()
    var simulated = TakeCoordinator(route: route, owner: .manual, shotID: shot.id, title: shot.title)
    simulated.uncertain()
    d.recordAttempt(simulated.record)
    try d.setTakeFlag(true, takeID: live.record.id)
    let liveAttempt = try #require(d.attempts(for: shot.id).first { $0.id == live.record.id })
    let demoAttempt = try #require(d.attempts(for: shot.id).first { $0.id == simulated.record.id })
    func label(_ attempt: ShotAttempt, simulatedOnly: Bool = false) -> String {
        ShotChecklistText.attemptSource(attempt, simulatedOnly: simulatedOnly, cameraDemo: camera.demo,
                                        demoAttemptIDs: d.demoAttemptIDs)
    }
    #expect(label(liveAttempt) == "Camera or phone")
    #expect(label(demoAttempt) == "Simulated · No video saved")
    #expect(label(liveAttempt, simulatedOnly: true) == "Simulated · No video saved")

    // Exit without connecting to a device and restore the pre-demo snapshot.
    await camera.select(camera.source, connect: false)
    #expect(!camera.demo && d.restoreDemoIfNeeded())
    #expect(d.attempts(for: shot.id).map(\.id) == [live.record.id])
    #expect(d.attempts(for: shot.id).first?.flagged == false)
    #expect(try Data(contentsOf: liveLog) == originalBytes)
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("Takes/\(simulated.record.id.uuidString).json").path))
    await camera.finish()
}
