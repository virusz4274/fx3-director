import Foundation
import StudioCore
import Testing
@testable import FX3Director

/// An in-memory camera/movie driver. It never opens USB, a network socket, or media.
@MainActor private final class WorkflowCamera: TetherCamera, CameraMovie {
    enum Failure: Error { case unexpectedStart, unexpectedStop, lostStopReply }

    private(set) var commands: [String] = []
    private(set) var rolling = false
    var loseNextStopReply = false
    var movie: (any CameraMovie)? { self }

    func open() async throws { commands.append("open") }
    func close() async throws { commands.append("close") }
    func readings() async throws -> [CameraReadout] { [] }
    func available() async throws -> Bool { true }
    func elapsed() async throws -> Int { rolling ? 1 : 0 }

    func start() async throws -> Int {
        commands.append("start")
        guard !rolling else { throw Failure.unexpectedStart }
        rolling = true
        return 1
    }

    func stop() async throws {
        commands.append("stop")
        guard rolling else { throw Failure.unexpectedStop }
        rolling = false
        if loseNextStopReply {
            loseNextStopReply = false
            throw Failure.lostStopReply
        }
    }
}

@MainActor private func waitForWorkflow(_ description: String, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(4))
    while !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    guard condition() else { throw CameraError("Timed out waiting for \(description).") }
}

/// Persistence is enabled but every archive and preference belongs to this test.
/// The MCP request is delivered in process; no listener or client registration is started.
@MainActor private final class WorkflowFixture {
    let suite: String
    let defaults: UserDefaults
    let directory: URL
    let recorder: WorkflowCamera
    let model: TetherModel
    let camera: Camera
    let director: Director
    let reader: PrompterSession
    let workspace: MCPWorkspace
    let clientID = UUID()
    var reopenedDirectors: [Director] = []

    init() throws {
        let suite = "RoadmapWorkflowTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = TestScratch.parent
            .appendingPathComponent("RoadmapWorkflowTests.\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let recorder = WorkflowCamera()
        // TetherModel defaults to usesUSB == false; its factory returns only this fake.
        let model = TetherModel(name: "In-memory recorder", setup: "", make: { recorder })
        let frames = FrameStore()
        let phones = BlackmagicPhones(defaults: defaults, makeChannel: { nil })
        let camera = Camera(frames: frames, phones: phones)
        camera.wantsLiveView = false
        let advisor = StudioAdvisor(registry: .init(providers: []), defaults: defaults)
        let director = Director(camera: camera, frames: frames, advisor: advisor,
                                defaults: defaults, directory: directory)
        director.speak = false
        let speech = PrompterSpeech { _, _, _ in
            throw CameraError("The workflow fixture cannot open a microphone.")
        }
        let reader = PrompterSession(director: director, directory: nil, speech: speech)

        self.suite = suite
        self.defaults = defaults
        self.directory = directory
        self.recorder = recorder
        self.model = model
        self.camera = camera
        self.director = director
        self.reader = reader
        self.workspace = MCPWorkspace(director: director, reader: reader, preferences: defaults,
                                      testPeerHealth: { _ in true })
    }

    func call(_ tool: String, _ arguments: AIJSON) async throws -> AIJSON {
        let message: AIJSON = ["label": "fixture", "tool": tool, "arguments": arguments]
        let bytes = try JSONSerialization.data(withJSONObject: message)
        let reply = await workspace.receive(clientID, data: bytes)
        let envelope = try #require(try JSONSerialization.jsonObject(with: reply) as? AIJSON)
        #expect(envelope["error"] as? Bool == false)
        return try #require(envelope["result"] as? AIJSON)
    }

    func attachFakeCamera() async throws {
        let source = CameraSource(id: "workflow.fixture", name: model.name, model: model)
        await camera.select(source, connect: false)
        camera.wantsLiveView = false
        try #require(camera.source == source && camera.tether.phase == .idle && !model.usesUSB)
        try await reconnectFakeCamera()
    }

    func reconnectFakeCamera() async throws {
        camera.tether.connect(model, demo: false, preview: false)
        try await waitForWorkflow("the fake camera to reconcile") {
            self.camera.isReady && self.camera.canRecord && !self.camera.recordingUnknown
        }
    }

    func reopen() -> Director {
        let frames = FrameStore()
        let phones = BlackmagicPhones(defaults: defaults, makeChannel: { nil })
        let camera = Camera(frames: frames, phones: phones)
        camera.wantsLiveView = false
        let advisor = StudioAdvisor(registry: .init(providers: []), defaults: defaults)
        let reopened = Director(camera: camera, frames: frames, advisor: advisor,
                                defaults: defaults, directory: directory)
        reopenedDirectors.append(reopened)
        return reopened
    }

    func logs() throws -> [String: Data] {
        let files = try FileManager.default.contentsOfDirectory(at: director.journalDirectory,
                                                                 includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        return try Dictionary(uniqueKeysWithValues: files.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
    }

    func clean() async {
        workspace.stop()
        reader.end(resumeDirector: false)
        director.task?.cancel()
        await director.task?.value
        let monitor = director.takeMonitor
        monitor?.cancel()
        await monitor?.value
        await camera.finish()
        await director.historyStore.waitForWrites()
        for reopened in reopenedDirectors {
            reopened.observationMonitor?.cancel()
            await reopened.historyStore.waitForWrites()
        }
        director.lighting.shutdown()
        defaults.removePersistentDomain(forName: suite)
        if director.historyStore.isIdleForTests && reopenedDirectors.allSatisfy({ $0.historyStore.isIdleForTests }) {
            try? FileManager.default.removeItem(at: directory)
        }
    }
}

@MainActor private func withWorkflowFixture(_ body: @MainActor (WorkflowFixture) async throws -> Void) async throws {
    let fixture = try WorkflowFixture()
    do {
        try #require(fixture.director.persists && !fixture.camera.simulatedOnly && !fixture.model.usesUSB)
        try await body(fixture)
        await fixture.clean()
    } catch {
        await fixture.clean()
        throw error
    }
}

private func existingWorkflowScript() throws -> Script {
    let data = Data(#"{"title":"Existing plan","look":"","shots":[{"title":"Existing shot","line":"Keep this","framing":"","light":"","seconds":3}]}"#.utf8)
    return try JSONDecoder().decode(Script.self, from: data)
}

private func reviewedWorkflowPlan(_ request: String) -> AIJSON {
    ["requestId": request, "title": "Three shot rehearsal", "look": "Soft window light",
     "shots": [
        ["title": "Opening", "line": "Welcome to our shoot", "framing": "Close", "light": "Soft key", "seconds": 3],
        ["title": "Details", "line": "Here are the details", "framing": "Medium", "light": "Keep the key", "seconds": 4],
        ["title": "Cutaway", "line": "", "framing": "Hands", "light": "Window", "seconds": 3]
     ] as [AIJSON]]
}

@Test @MainActor func roadmapWorkflowReviewedMCPPlanRunsLocallyAndPersistsEveryAttempt() async throws {
    try await withWorkflowFixture { f in
        let d = f.director
        let old = try existingWorkflowScript()
        d.script = old
        let scriptFile = f.directory.appendingPathComponent("script.json")
        let originalArchive = try Data(contentsOf: scriptFile)
        let separateDraft = "A separate reader draft must not be replaced."
        f.reader.draft = separateDraft
        f.reader.useDraft = true

        // Staging and cancelling are not approval and must not change either local draft.
        let firstArguments = reviewedWorkflowPlan("cancelled-plan")
        let pending = try await f.call("stage_shot_plan", firstArguments)
        try #require(pending["status"] as? String == "pending_review")
        let cancelledID = try #require(pending["id"] as? String)
        let client = try #require(f.workspace.clients.first)
        #expect(f.workspace.needsAttention && !f.workspace.running)
        #expect(d.script == old && f.reader.draft == separateDraft)
        #expect(try Data(contentsOf: scriptFile) == originalArchive)
        f.workspace.cancel(client, id: cancelledID)
        let cancelled = try await f.call("get_operation_status", ["id": cancelledID])
        #expect(cancelled["status"] as? String == "cancelled")
        let duplicate = try await f.call("stage_shot_plan", firstArguments)
        #expect(duplicate["id"] as? String == cancelledID && duplicate["status"] as? String == "cancelled")
        #expect(d.script == old && f.reader.draft == separateDraft)
        #expect(try Data(contentsOf: scriptFile) == originalArchive)

        let retry = try await f.call("stage_shot_plan", reviewedWorkflowPlan("approved-plan"))
        try #require(retry["status"] as? String == "pending_review")
        let approvedID = try #require(retry["id"] as? String)
        #expect(approvedID != cancelledID && f.workspace.needsAttention)
        await f.workspace.accept(client, id: cancelledID) // A late click cannot approve the retry.
        #expect(d.script == old && f.workspace.needsAttention)
        #expect(try Data(contentsOf: scriptFile) == originalArchive)
        await f.workspace.accept(client, id: approvedID)
        let applied = try await f.call("get_operation_status", ["id": approvedID])
        #expect(applied["status"] as? String == "applied")
        let plan = try #require(d.script)
        try #require(plan.shots.count == 3)
        let shotIDs = plan.shots.map(\.id)
        #expect(Set(shotIDs).count == 3 && !shotIDs.contains(old.shots[0].id))
        #expect(plan.title == "Three shot rehearsal" && plan.look == "Soft window light")
        #expect(plan.shots.map(\.title) == ["Opening", "Details", "Cutaway"])
        #expect(plan.shots.map(\.line) == ["Welcome to our shoot", "Here are the details", ""])
        #expect(plan.shots.map(\.framing) == ["Close", "Medium", "Hands"])
        #expect(plan.shots.map(\.light) == ["Soft key", "Keep the key", "Window"])
        #expect(plan.shots.map(\.seconds) == [3, 4, 3] && plan.shots.map(\.takes) == [0, 0, 0])
        #expect(plan.shots.map(\.good) == [false, false, false] && d.shot?.id == shotIDs[0])
        let approvedArchive = try JSONDecoder().decode(Script.self, from: Data(contentsOf: scriptFile))
        #expect(approvedArchive.shots == plan.shots)
        #expect(f.reader.draft == separateDraft && f.reader.useDraft == true && !f.reader.active)
        #expect(f.recorder.commands.isEmpty && d.scriptProblem == nil)

        // Finish on the Mac with no connected client and no embedded AI providers.
        f.workspace.disconnect(client)
        #expect(f.workspace.clients.isEmpty && !f.workspace.running)
        #expect(d.advisor.registry.providers.isEmpty && d.advisor.providerID.isEmpty)
        #expect(d.advisor.sharingMode == .off && !d.advisor.allowsBackground)
        try await f.attachFakeCamera()
        f.reader.choose(.overlay)
        f.reader.startShots()
        try #require(f.reader.followsShots && f.reader.active)
        #expect(f.reader.frame?.words == ["Welcome", "to", "our", "shoot"])
        #expect(f.reader.frame?.paused == true && !f.reader.speech.active)

        // The first stop is sent once but its reply is lost. The fake then
        // reports idle on reconnect; uncertainty remains in the take history.
        f.recorder.loseNextStopReply = true
        d.toggleRecord()
        await d.task?.value
        let firstTake = try #require(d.manualTake?.record.id)
        #expect(f.camera.recording && f.recorder.rolling)
        f.reader.syncShot()
        #expect(f.reader.frame?.paused == false && !f.reader.speech.active)
        d.toggleRecord()
        try await waitForWorkflow("the uncertain fake stop to be logged") {
            d.manualTake == nil && !d.recorderBusy && f.camera.tether.phase == .idle
        }
        #expect(f.camera.recordingUnknown && !f.recorder.rolling)
        let uncertain = try #require(d.attempts(for: shotIDs[0]).first { $0.id == firstTake })
        #expect(uncertain.outcome == .unknown && !uncertain.flagged)
        #expect(d.takeCount(for: shotIDs[0]) == 1 && d.shot?.takes == 0)
        f.reader.syncShot()
        #expect(f.reader.frame?.paused == true)

        try await f.reconnectFakeCamera()
        try ShotChecklistActions.setFlag(true, takeID: firstTake, director: d,
                                         expecting: .init(director: d))
        f.reader.step(1)
        #expect(f.reader.frame?.index == 1)
        let commandsBeforeRetake = f.recorder.commands.filter { $0 == "start" || $0 == "stop" }
        try ShotChecklistActions.retake(expectedShotID: shotIDs[0], expecting: .init(director: d),
                                        director: d, reader: f.reader)
        #expect(d.shot?.id == shotIDs[0] && !f.camera.recording)
        #expect(f.reader.frame?.index == 0 && f.reader.frame?.paused == true)
        #expect(f.recorder.commands.filter { $0 == "start" || $0 == "stop" } == commandsBeforeRetake)

        d.toggleRecord()
        await d.task?.value
        let secondTake = try #require(d.manualTake?.record.id)
        try #require(secondTake != firstTake && f.camera.recording)
        f.reader.syncShot()
        #expect(f.reader.frame?.paused == false)
        d.toggleRecord()
        try await waitForWorkflow("the second fake take to stop") {
            d.manualTake == nil && !d.recorderBusy && !f.camera.recording && !f.camera.busy
        }
        f.reader.syncShot()
        #expect(f.reader.frame?.paused == true)
        #expect(f.recorder.commands.filter { $0 == "start" || $0 == "stop" } == ["start", "stop", "start", "stop"])
        await d.historyStore.waitForFlagWrites()
        let attempts = d.attempts(for: shotIDs[0])
        #expect(Set(attempts.map(\.id)) == Set([firstTake, secondTake]))
        #expect(attempts.first { $0.id == firstTake }?.outcome == .unknown)
        #expect(attempts.first { $0.id == firstTake }?.flagged == true)
        #expect(attempts.first { $0.id == secondTake }?.outcome == .stopped)
        #expect(attempts.first { $0.id == secondTake }?.flagged == false)
        #expect(d.takeCount(for: shotIDs[0]) == 2 && d.shot?.takes == 1)

        let completedRevision = ShotChecklistActions.Context(director: d)
        try ShotChecklistActions.doneAndNext(expectedShotID: shotIDs[0], expecting: completedRevision,
                                             director: d, reader: f.reader)
        #expect(throws: ShotPlanError.self) {
            try ShotChecklistActions.doneAndNext(expectedShotID: shotIDs[0], expecting: completedRevision,
                                                 director: d, reader: f.reader)
        }
        #expect(d.script?.shots.map(\.good) == [true, false, false] && d.shot?.id == shotIDs[1])
        #expect(f.reader.frame?.words == ["Here", "are", "the", "details"])
        #expect(f.reader.draft == separateDraft && !f.reader.speech.active)

        await d.historyStore.waitForWrites()
        let reopened = f.reopen()
        #expect(reopened.shot?.id == shotIDs[1] && reopened.script?.shots.map(\.good) == [true, false, false])
        #expect(reopened.takeCount(for: shotIDs[0]) == 2 && reopened.historyProblem == nil)
        let reopenedAttempts = reopened.attempts(for: shotIDs[0])
        #expect(Set(reopenedAttempts.map(\.id)) == Set([firstTake, secondTake]))
        #expect(reopenedAttempts.first { $0.id == firstTake }?.outcome == .unknown)
        #expect(reopenedAttempts.first { $0.id == firstTake }?.flagged == true)
        #expect(reopenedAttempts.first { $0.id == secondTake }?.outcome == .stopped)
        let logsBeforeClear = try f.logs()
        #expect(logsBeforeClear.count == 2)
        try reopened.setShotDone(false, shotID: shotIDs[0])
        try ShotChecklistActions.setFlag(false, takeID: firstTake, director: reopened,
                                         expecting: .init(director: reopened))
        await reopened.historyStore.waitForFlagWrites()
        #expect(try f.logs() == logsBeforeClear)
        let cleared = f.reopen()
        #expect(cleared.script?.shots.map(\.good) == [false, false, false] && cleared.shot?.id == shotIDs[1])
        #expect(cleared.takeCount(for: shotIDs[0]) == 2)
        #expect(cleared.attempts(for: shotIDs[0]).first { $0.id == firstTake }?.flagged == false)
        #expect(cleared.attempts(for: shotIDs[0]).first { $0.id == firstTake }?.outcome == .unknown)
        #expect(cleared.attempts(for: shotIDs[0]).first { $0.id == secondTake }?.outcome == .stopped)
        #expect(f.workspace.clients.isEmpty && f.reader.draft == separateDraft)
    }
}

@Test @MainActor func roadmapWorkflowClearingMetadataPreservesReferencedMediaAndJournal() async throws {
    try await withWorkflowFixture { f in
        let d = f.director
        d.script = try existingWorkflowScript()
        let shot = try #require(d.shot)
        let media = f.directory.appendingPathComponent("synthetic-original.mov")
        let contents = Data("Synthetic media fixture; not a recording.".utf8)
        try contents.write(to: media)

        // Use the real coordinator with synthetic OBS observations. This is a
        // linked output path, not a real OBS session or an actual recording.
        let camera = UUID(), recorder = UUID(), start = Date(timeIntervalSince1970: 100)
        func route(_ since: Date?) -> RecordingRoute {
            .init(destination: .obs, camera: camera, recorder: recorder, format: "fixture", since: since)
        }
        var take = TakeCoordinator(route: route(nil), owner: .manual, shotID: shot.id, title: shot.title)
        let startsRecorder = try take.arm(current: route(nil), cancelled: false)
        #expect(startsRecorder)
        d.recordAttempt(take.record)
        try take.confirm(route(start), at: start, offset: 0)
        d.recordAttempt(take.record)
        let stopsRecorder = try take.requestStop(route(start), at: start.addingTimeInterval(4), explicit: true)
        #expect(stopsRecorder)
        try take.confirmStop(route(nil), at: start.addingTimeInterval(4), path: media.path)
        d.recordAttempt(take.record)
        d.countCompletedTake(take)
        try d.setTakeFlag(true, takeID: take.record.id)
        try d.setShotDone(true, shotID: shot.id)
        await d.historyStore.waitForWrites()
        let before = try f.logs()
        #expect(before.count == 1 && d.takeCount(for: shot.id) == 1)

        let reopened = f.reopen()
        let saved = try #require(reopened.attempts(for: shot.id).first { $0.id == take.record.id })
        #expect(saved.flagged && saved.outcome == .stopped && saved.record.outputPath == media.path)
        #expect(reopened.shot?.good == true)
        try reopened.setShotDone(false, shotID: shot.id)
        try reopened.setTakeFlag(false, takeID: take.record.id)
        await reopened.historyStore.waitForFlagWrites()
        #expect(try f.logs() == before)
        #expect(try Data(contentsOf: media) == contents)
        let cleared = f.reopen()
        let after = try #require(cleared.attempts(for: shot.id).first { $0.id == take.record.id })
        #expect(cleared.shot?.good == false && !after.flagged)
        #expect(after.outcome == .stopped && after.record.outputPath == media.path)
        #expect(cleared.takeCount(for: shot.id) == 1)
    }
}

@Test @MainActor func roadmapWorkflowContinuousOBSSectionLeavesEnclosingFileRolling() async throws {
    try await withWorkflowFixture { f in
        let d = f.director
        let data = Data(#"{"title":"Sections","look":"","shots":[{"title":"First","line":"One","framing":"","light":"","seconds":3},{"title":"Second","line":"Two","framing":"","light":"","seconds":3}]}"#.utf8)
        d.script = try JSONDecoder().decode(Script.self, from: data)
        let shots = try #require(d.script?.shots)
        let start = Date(timeIntervalSince1970: 1_000)
        @MainActor func route(_ since: Date?) -> RecordingRoute {
            .init(destination: .obs, camera: d.camera.sessionID, recorder: d.obs.sessionID,
                  format: d.obs.format.rawValue, since: since)
        }

        // Published state and coordinator observations stand in for OBS; no
        // socket, OBS transport, or physical recorder is started or stopped.
        var manual = TakeCoordinator(route: route(nil), owner: .manual, shotID: shots[0].id, title: shots[0].title)
        let startsFile = try manual.arm(current: route(nil), cancelled: false)
        #expect(startsFile)
        d.obs.state = .ready
        d.obs.recording = true
        d.obs.recordingSince = start
        try manual.confirm(route(start), at: start, offset: 0)
        d.manualTake = manual
        d.recordAttempt(manual.record)
        #expect(d.takeCount(for: shots[0].id) == 1)

        var section = TakeCoordinator(route: route(start), owner: .timed,
                                      shotID: shots[0].id, title: shots[0].title,
                                      parentTakeID: manual.record.id)
        let startsAnotherFile = try section.arm(current: route(start), cancelled: false)
        #expect(!startsAnotherFile)
        try section.confirm(route(start), at: start.addingTimeInterval(20), offset: 20)
        d.recordAttempt(section.record)
        // A pending section alone must not hide the enclosing recording.
        #expect(d.takeCount(for: shots[0].id) == 2)
        #expect(d.attempts(for: shots[0].id).first { $0.id == manual.record.id }?.countsAsAttempt == true)
        let stopsFile = try section.requestStop(route(start), at: start.addingTimeInterval(23))
        #expect(!stopsFile && section.record.outcome == .marked && section.record.offset == 20)
        d.recordAttempt(section.record)
        d.countCompletedTake(section)
        #expect(d.obs.recording && d.obs.recordingSince == start && manual.stillRecording(route(start)))
        #expect(d.shot?.takes == 1 && d.takeCount(for: shots[0].id) == 1)
        #expect(d.attempts(for: shots[0].id).first { $0.id == manual.record.id }?.countsAsAttempt == false)
        #expect(d.attempts(for: shots[0].id).first { $0.id == section.record.id }?.countsAsAttempt == true)

        // Advancing a completed shot between sections leaves the same OBS file rolling.
        try ShotChecklistActions.doneAndNext(expectedShotID: shots[0].id, expecting: .init(director: d),
                                             director: d, reader: f.reader)
        #expect(d.shot?.id == shots[1].id && d.script?.shots[0].good == true && d.obs.recording)

        // A section for the next shot still belongs to the same enclosing file.
        var nextSection = TakeCoordinator(route: route(start), owner: .timed,
                                          shotID: shots[1].id, title: shots[1].title,
                                          parentTakeID: manual.record.id)
        let nextStartsFile = try nextSection.arm(current: route(start), cancelled: false)
        #expect(!nextStartsFile)
        try nextSection.confirm(route(start), at: start.addingTimeInterval(25), offset: 25)
        let nextStopsFile = try nextSection.requestStop(route(start), at: start.addingTimeInterval(28))
        #expect(!nextStopsFile && nextSection.record.outcome == .marked)
        d.recordAttempt(nextSection.record)
        d.countCompletedTake(nextSection)
        #expect(d.obs.recording && d.takeCount(for: shots[0].id) == 1 && d.takeCount(for: shots[1].id) == 1)

        // Finish the enclosing file in the synthetic coordinator. It remains
        // in history but must not increment the legacy section count again.
        let explicitStop = try manual.requestStop(route(start), at: start.addingTimeInterval(30), explicit: true)
        #expect(explicitStop)
        d.obs.recording = false
        try manual.confirmStop(route(nil), at: start.addingTimeInterval(30))
        d.recordAttempt(manual.record)
        d.countCompletedTake(manual)
        d.manualTake = nil
        await d.historyStore.waitForWrites()
        #expect(d.script?.shots[0].takes == 1 && !d.obs.recording)
        let attempts = d.attempts(for: shots[0].id)
        #expect(Set(attempts.map(\.id)) == Set([manual.record.id, section.record.id]))
        #expect(attempts.first { $0.id == section.record.id }?.outcome == .marked)
        #expect(attempts.first { $0.id == manual.record.id }?.outcome == .stopped)
        #expect(attempts.first { $0.id == manual.record.id }?.countsAsAttempt == false)
        let reopened = f.reopen()
        #expect(reopened.shot?.id == shots[1].id && reopened.script?.shots[0].good == true)
        #expect(reopened.script?.shots.map(\.takes) == [1, 1])
        #expect(reopened.takeCount(for: shots[0].id) == 1 && reopened.takeCount(for: shots[1].id) == 1)
        #expect(Set(reopened.attempts(for: shots[0].id).map(\.id)) == Set([manual.record.id, section.record.id]))
        #expect(reopened.attempts(for: shots[0].id).first { $0.id == manual.record.id }?.countsAsAttempt == false)
        #expect(reopened.attempts(for: shots[0].id).first { $0.id == section.record.id }?.record.parentTakeID == manual.record.id)
        #expect(reopened.attempts(for: shots[1].id).first { $0.id == nextSection.record.id }?.record.parentTakeID == manual.record.id)
    }
}
