import Foundation
import StudioCore
import Testing
@testable import FX3Director

/// Blocks only the isolated journal worker; it never holds the main actor.
private final class AsyncJournalGate: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var hasEntered = false
    private var hasReleased = false

    var entered: Bool {
        lock.lock(); defer { lock.unlock() }
        return hasEntered
    }

    func check(_ stage: TakeJournal.WriteStage) {
        guard stage == .openedDirectory else { return }
        lock.lock()
        let shouldWait = !hasEntered
        if shouldWait { hasEntered = true }
        lock.unlock()
        if shouldWait { semaphore.wait() }
    }

    func release() {
        lock.lock()
        let shouldSignal = !hasReleased
        hasReleased = true
        lock.unlock()
        if shouldSignal { semaphore.signal() }
    }
}

/// Controls only an isolated journal worker. Each opening is one ordered write
/// attempt; post-commit faults model an acknowledgement that cannot be trusted.
private final class RetryJournalProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let failOpen: Set<Int>, failAfterCommit: Set<Int>
    private let holds: [Int: DispatchSemaphore]
    private var openings = 0

    init(failOpen: Set<Int> = [], holdOpen: Set<Int> = [], failAfterCommit: Set<Int> = []) {
        self.failOpen = failOpen
        self.failAfterCommit = failAfterCommit
        holds = Dictionary(uniqueKeysWithValues: holdOpen.map { ($0, DispatchSemaphore(value: 0)) })
    }

    var openedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return openings
    }

    func check(_ stage: TakeJournal.WriteStage) throws {
        if stage == .openedDirectory {
            lock.lock()
            openings += 1
            let attempt = openings
            let hold = holds[attempt]
            let fail = failOpen.contains(attempt)
            lock.unlock()
            hold?.wait()
            if fail { throw POSIXError(.EIO) }
        } else if stage == .didCoordinate {
            lock.lock()
            let fail = failAfterCommit.contains(openings)
            lock.unlock()
            if fail { throw POSIXError(.EIO) }
        }
    }

    func release(_ attempt: Int) { holds[attempt]?.signal() }
    func releaseAll() { holds.values.forEach { $0.signal() } }
}

/// Purely synthetic movie state; this fixture cannot discover or open hardware.
@MainActor private final class AsyncJournalCamera: TetherCamera, CameraMovie {
    var movie: (any CameraMovie)? { self }
    private(set) var rolling = false
    private(set) var starts = 0, stops = 0
    func open() async throws {}
    func close() async throws {}
    func readings() async throws -> [CameraReadout] { [] }
    func available() async throws -> Bool { true }
    func elapsed() async throws -> Int { rolling ? 1 : 0 }
    func start() async throws -> Int { starts += 1; rolling = true; return 1 }
    func stop() async throws { stops += 1; rolling = false }
    func startOnBody() { rolling = true }
    func stopOnBody() { rolling = false }
}

@MainActor private func waitForJournalFixture(_ condition: @MainActor () -> Bool) async throws {
    for _ in 0..<400 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw CameraError("Timed out waiting for the isolated journal fixture.")
}

@MainActor private final class AsyncJournalFixture {
    let root: URL
    let suite: String
    let defaults: UserDefaults
    let gate: AsyncJournalGate
    let recorder: AsyncJournalCamera
    let camera: Camera
    let director: Director

    init(queueLimit: Int = TakeJournalWriter.defaultLimit,
         journalTestHook: ((TakeJournal.WriteStage) throws -> Void)? = nil) throws {
        root = TestScratch.parent.appendingPathComponent("AsyncTakeJournal-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        suite = "AsyncTakeJournal.\(UUID())"
        defaults = UserDefaults(suiteName: suite)!
        gate = AsyncJournalGate()
        recorder = AsyncJournalCamera()
        let frames = FrameStore()
        camera = Camera(frames: frames, phones: BlackmagicPhones(defaults: defaults, makeChannel: { nil }))
        camera.wantsLiveView = false
        let gate = gate
        let obs = OBS { _, _ in throw CameraError("Unexpected OBS request in journal fixture") }
        director = Director(camera: camera, frames: frames, obs: obs, defaults: defaults, directory: root,
                            journalQueueLimit: queueLimit, journalTestHook: { stage in
                                gate.check(stage)
                                try journalTestHook?(stage)
                            })
        director.speak = false
    }

    func connect() async throws {
        let recorder = recorder
        let model = TetherModel(name: "In-memory recorder", setup: "", make: { recorder })
        let source = CameraSource(id: "fixture.async-journal", name: model.name, model: model)
        await camera.select(source, connect: false)
        camera.wantsLiveView = false
        camera.tether.connect(model, demo: false, preview: false)
        try await waitForJournalFixture { self.camera.isReady && self.camera.canRecord }
    }

    func reconnect() async throws {
        let recorder = recorder
        let model = TetherModel(name: "In-memory recorder", setup: "", make: { recorder })
        camera.tether.connect(model, demo: false, preview: false)
        try await waitForJournalFixture { self.camera.isReady && !self.camera.recordingUnknown }
    }

    func cleanup() {
        gate.release()
        director.stopEverything()
        camera.shutdown()
        defaults.removePersistentDomain(forName: suite)
        // Never remove a fixture while its worker can still write to it.
        if director.historyStore.isIdleForTests { try? FileManager.default.removeItem(at: root) }
    }
}

@MainActor private func retryFixtureRecord(_ f: AsyncJournalFixture, title: String) -> TakeRecord {
    let session = f.camera.sessionID
    let route = RecordingRoute(destination: .card, camera: session, recorder: session, format: "", since: nil)
    return TakeCoordinator(route: route, owner: .manual, shotID: nil, title: title).record
}

@Test @MainActor func heldJournalDoesNotBlockRecordingStopAndRetriesNewestSnapshots() async throws {
    let f = try AsyncJournalFixture(queueLimit: 1)
    defer { f.cleanup() }
    try await f.connect()
    let d = f.director

    d.toggleRecord()
    try await waitForJournalFixture { f.gate.entered && d.manualTake != nil && d.busy == nil }
    let first = try #require(d.manualTake?.record.id)
    #expect(d.historyStore.recordsIncomplete)
    #expect(d.historyProblem?.contains(ShotHistoryStore.fullQueueMessage) == true)
    d.toggleRecord()
    try await waitForJournalFixture { f.recorder.stops == 1 && d.manualTake == nil && !d.recorderBusy }
    #expect(!f.recorder.rolling && d.historyStore.attempts.first { $0.id == first }?.outcome == .stopped)
    #expect(d.historyProblem?.contains(ShotHistoryStore.fullQueueMessage) == true)

    // Another take and Stop also finish while the first storage operation is
    // held. Queue overflow retains the latest versions, not stale intermediates.
    d.toggleRecord()
    try await waitForJournalFixture { d.manualTake != nil && d.busy == nil }
    let second = try #require(d.manualTake?.record.id)
    #expect(second != first)
    d.toggleRecord()
    try await waitForJournalFixture { f.recorder.stops == 2 && d.manualTake == nil && !d.recorderBusy }
    #expect(f.recorder.starts == 2 && !f.recorder.rolling && f.gate.entered)
    #expect(d.historyStore.attempts.first { $0.id == second }?.outcome == .stopped)

    f.gate.release()
    await d.historyStore.waitForWrites()
    #expect(!d.historyStore.recordsIncomplete && d.historyProblem == nil)
    for id in [first, second] {
        let file = d.journalDirectory.appendingPathComponent(id.uuidString + ".json")
        let saved = try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: file))
        #expect(saved.id == id && saved.outcome == .stopped)
    }
    await f.camera.finish()
}

@Test @MainActor func liveJournalAcknowledgementDuringDemoKeepsDemoAndLiveStateSeparate() async throws {
    let f = try AsyncJournalFixture()
    defer { f.cleanup() }
    let d = f.director
    let shot = Shot(title: "Live shot", line: "", framing: "", light: "", seconds: 3)
    d.script = Script(title: "Live plan", look: "", shots: [shot])
    let session = f.camera.sessionID
    let route = RecordingRoute(destination: .card, camera: session, recorder: session, format: "", since: nil)
    var live = TakeCoordinator(route: route, owner: .manual, shotID: shot.id, title: "Live")
    live.uncertain()
    d.captureAttemptOrigin(live.record)
    d.recordAttempt(live.record)
    try await waitForJournalFixture { f.gate.entered }
    #expect(d.historyProblem?.contains(ShotHistoryStore.pendingUpdateMessage) == true)

    f.camera.startDemo()
    try #require(f.camera.demo)
    try d.setTakeFlag(true, takeID: live.record.id) // Temporary demo flag only.
    var demo = TakeCoordinator(route: route, owner: .manual, shotID: shot.id, title: "Demo")
    demo.uncertain()
    d.captureAttemptOrigin(demo.record)
    d.recordAttempt(demo.record)
    f.gate.release()
    await d.historyStore.waitForWrites()
    #expect(d.attempts(for: shot.id).first { $0.id == live.record.id }?.flagged == true)
    #expect(d.attempts(for: shot.id).contains { $0.id == demo.record.id })
    #expect(d.historyProblem == nil)

    f.camera.disconnect()
    #expect(d.restoreDemoIfNeeded())
    #expect(d.attempts(for: shot.id).map(\.id) == [live.record.id])
    #expect(d.attempts(for: shot.id).first?.flagged == false && d.historyProblem == nil)
    let liveFile = d.journalDirectory.appendingPathComponent(live.record.id.uuidString + ".json")
    let demoFile = d.journalDirectory.appendingPathComponent(demo.record.id.uuidString + ".json")
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: liveFile)) == live.record)
    #expect(!FileManager.default.fileExists(atPath: demoFile.path))
}

@Test @MainActor func externallyStartedCameraIsLoggedWithoutWaitingForStorageBeforeStop() async throws {
    let f = try AsyncJournalFixture(queueLimit: 1)
    defer { f.cleanup() }
    let d = f.director
    let shot = Shot(title: "Body-started shot", line: "", framing: "", light: "", seconds: 3)
    d.script = Script(title: "Plan", look: "", shots: [shot])
    try await f.connect()
    d.observeExternalTakes() // Establish a confirmed idle baseline.
    f.recorder.startOnBody()
    try await waitForJournalFixture {
        f.gate.entered && d.attempts(for: shot.id).contains { $0.record.observedExternally == true }
    }
    let attempt = try #require(d.attempts(for: shot.id).first)
    #expect(attempt.outcome == .recording && attempt.record.shotID == shot.id)
    #expect(d.takeCount(for: shot.id) == 1 && d.takeCountIsUncertain(for: shot.id))
    #expect(ShotChecklistText.attemptSource(attempt, simulatedOnly: false, cameraDemo: false, demoAttemptIDs: []) ==
            "Camera or phone · observed externally")

    d.toggleRecord() // The held journal must not hold the fake camera Stop.
    try await waitForJournalFixture { f.recorder.stops == 1 && !f.camera.recording && !d.recorderBusy }
    try await waitForJournalFixture { d.attempts(for: shot.id).first?.outcome == .stopped }
    #expect(f.recorder.starts == 0 && f.gate.entered)
    #expect(d.shot?.takes == 0 && d.takeCount(for: shot.id) == 1)
    try d.setTakeFlag(true, takeID: attempt.id)

    f.gate.release()
    await d.historyStore.waitForWrites()
    let frames = FrameStore()
    let camera = Camera(frames: frames, phones: BlackmagicPhones(defaults: f.defaults, makeChannel: { nil }))
    let reopened = Director(camera: camera, frames: frames, defaults: f.defaults, directory: f.root)
    let saved = try #require(reopened.attempts(for: shot.id).first)
    #expect(saved.id == attempt.id && saved.outcome == .stopped && saved.flagged)
    #expect(saved.record.observedExternally == true && saved.record.shotID == shot.id)
    #expect(reopened.takeCount(for: shot.id) == 1 && reopened.takeCountIsUncertain(for: shot.id))
    await f.camera.finish()
}

@Test @MainActor func externalRecordingReconnectKeepsUnknownWithoutDuplicateAdoption() async throws {
    let f = try AsyncJournalFixture()
    defer { f.cleanup() }
    f.gate.release()
    let d = f.director
    let shot = Shot(title: "Reconnect shot", line: "", framing: "", light: "", seconds: 3)
    d.script = Script(title: "Plan", look: "", shots: [shot])
    try await f.connect()
    d.observeExternalTakes()
    f.recorder.startOnBody()
    try await waitForJournalFixture { d.attempts(for: shot.id).first?.outcome == .recording }
    let first = try #require(d.attempts(for: shot.id).first?.id)

    // Simulate a lost transport while the fake body continues recording.
    f.camera.tether.disconnect()
    try await waitForJournalFixture {
        f.camera.tether.phase == .idle && d.attempts(for: shot.id).first?.outcome == .unknown
    }
    await d.historyStore.waitForWrites()
    try await f.reconnect()
    try #require(f.camera.recording && f.recorder.rolling)
    for _ in 0..<3 {
        d.observeExternalTakes()
        try await Task.sleep(for: .milliseconds(100))
    }
    #expect(d.attempts(for: shot.id).map(\.id) == [first])
    #expect(d.attempts(for: shot.id).first?.outcome == .unknown)

    // Once confirmed idle, a genuinely later observed transition is separate.
    f.recorder.stopOnBody()
    try await waitForJournalFixture { !f.camera.recording }
    d.observeExternalTakes()
    f.recorder.startOnBody()
    try await waitForJournalFixture { d.attempts(for: shot.id).count == 2 }
    let second = try #require(d.attempts(for: shot.id).first { $0.id != first })
    #expect(second.outcome == .recording && second.record.observedExternally == true)
    d.toggleRecord()
    try await waitForJournalFixture { f.recorder.stops == 1 && !f.camera.recording && !d.recorderBusy }
    try await waitForJournalFixture { d.attempts(for: shot.id).first { $0.id == second.id }?.outcome == .stopped }
    await d.historyStore.waitForWrites()
    #expect(d.takeCount(for: shot.id) == 2 && d.takeCountIsUncertain(for: shot.id))
    await f.camera.finish()
}

@Test @MainActor func cameraDemoDoesNotLabelLiveOBSAsSimulated() async throws {
    let f = try AsyncJournalFixture()
    defer { f.cleanup() }
    f.gate.release()
    let d = f.director
    let shot = Shot(title: "OBS shot", line: "", framing: "", light: "", seconds: 3)
    d.script = Script(title: "Plan", look: "", shots: [shot])
    d.obs.state = .ready
    d.observeExternalTakes()
    d.obs.recording = true
    d.observeExternalTakes()
    let live = try #require(d.attempts(for: shot.id).first)
    #expect(live.record.destination == .obs && live.record.observedExternally == true)

    // The test toggles only an in-memory OBS stub; camera demo is not proof
    // that a connected OBS recorder is simulated.
    f.camera.startDemo()
    d.observeExternalTakes()
    #expect(d.attempts(for: shot.id).first?.outcome == .unknown)
    d.obs.recording = false
    d.observeExternalTakes()
    d.obs.recording = true
    d.observeExternalTakes()
    #expect(d.attempts(for: shot.id).map(\.id) == [live.id])
    #expect(!d.demoAttemptIDs.contains(live.id))

    f.camera.disconnect()
    #expect(d.restoreDemoIfNeeded())
    d.observeExternalTakes() // Already rolling: do not adopt it again.
    #expect(d.attempts(for: shot.id).map(\.id) == [live.id])
    #expect(d.attempts(for: shot.id).first?.outcome == .unknown)
    d.obs.recording = false
    d.observeExternalTakes()
    d.obs.recording = true
    d.observeExternalTakes()
    #expect(d.attempts(for: shot.id).count == 2)
    d.obs.recording = false
    d.observeExternalTakes()
    await d.historyStore.waitForWrites()
}

@Test @MainActor func failedTakeLogCanBeRetriedWithoutAnotherLifecycleUpdate() async throws {
    let probe = RetryJournalProbe(failOpen: [1], holdOpen: [2])
    let f = try AsyncJournalFixture(journalTestHook: probe.check)
    defer { probe.releaseAll(); f.cleanup() }
    f.gate.release()
    let d = f.director
    let record = retryFixtureRecord(f, title: "Transient failure")
    d.captureAttemptOrigin(record)
    d.recordAttempt(record)
    await d.historyStore.waitForWrites()
    let failed = d.historyStore.snapshot()
    let oldToken = try #require(failed.latestWrites[record.id])
    let oldRevision = d.historyStore.writeRevision
    #expect(probe.openedCount == 1 && failed.failedWrites.contains(record.id))
    #expect(d.historyStore.unsavedStatus == .needsAttention && d.canRetryFailedTakeLogs)
    #expect(d.shotHistory.first?.record == record)

    #expect(d.retryFailedTakeLogs() == 1)
    try await waitForJournalFixture { probe.openedCount == 2 }
    let saving = d.historyStore.snapshot()
    let retryToken = try #require(saving.latestWrites[record.id])
    #expect(retryToken != oldToken && saving.pendingWrites[record.id] == retryToken)
    #expect(d.historyStore.writeRevision != oldRevision && d.historyStore.unsavedStatus == .saving)
    #expect(!d.canRetryFailedTakeLogs && d.retryFailedTakeLogs() == 0)
    #expect(d.historyStore.snapshot().latestWrites[record.id] == retryToken)

    probe.release(2)
    await d.historyStore.waitForWrites()
    let file = d.journalDirectory.appendingPathComponent(record.id.uuidString + ".json")
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: file)) == record)
    #expect(d.historyStore.unsavedStatus == nil && d.historyProblem == nil && !d.canRetryFailedTakeLogs)
}

@Test @MainActor func aHeldExplicitRetryDoesNotBlockSyntheticCameraStop() async throws {
    let probe = RetryJournalProbe(failOpen: [1], holdOpen: [2])
    let f = try AsyncJournalFixture(journalTestHook: probe.check)
    defer { probe.releaseAll(); f.cleanup() }
    f.gate.release()
    try await f.connect()
    let d = f.director
    let record = retryFixtureRecord(f, title: "Earlier failed log")
    d.captureAttemptOrigin(record)
    d.recordAttempt(record)
    await d.historyStore.waitForWrites()
    #expect(d.retryFailedTakeLogs() == 1)
    try await waitForJournalFixture { probe.openedCount == 2 }

    d.toggleRecord()
    try await waitForJournalFixture { d.manualTake != nil && d.busy == nil }
    let takeID = try #require(d.manualTake?.record.id)
    d.toggleRecord()
    try await waitForJournalFixture { f.recorder.stops == 1 && d.manualTake == nil && !d.recorderBusy }
    #expect(!f.recorder.rolling && probe.openedCount == 2)
    #expect(d.historyStore.attempts.first { $0.id == takeID }?.outcome == .stopped)

    probe.release(2)
    await d.historyStore.waitForWrites()
    #expect(d.historyStore.unsavedStatus == nil)
    let file = d.journalDirectory.appendingPathComponent(takeID.uuidString + ".json")
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: file)).outcome == .stopped)
    await f.camera.finish()
}

@Test @MainActor func explicitRetryKeepsFIFOAndCannotClearANewerPendingGeneration() async throws {
    let probe = RetryJournalProbe(failOpen: [1], holdOpen: [2, 4])
    let f = try AsyncJournalFixture(journalTestHook: probe.check)
    defer { probe.releaseAll(); f.cleanup() }
    f.gate.release()
    let d = f.director
    var reports: [TakeJournalWriteReport] = []
    let forward = try #require(d.historyStore.onWrite)
    d.historyStore.onWrite = { report in reports.append(report); forward(report) }

    var first = retryFixtureRecord(f, title: "First")
    d.captureAttemptOrigin(first)
    d.recordAttempt(first)
    await d.historyStore.waitForWrites()
    #expect(d.canRetryFailedTakeLogs)

    let second = retryFixtureRecord(f, title: "Already queued")
    d.captureAttemptOrigin(second)
    d.recordAttempt(second)
    try await waitForJournalFixture { probe.openedCount == 2 }
    #expect(d.retryFailedTakeLogs() == 1)
    let retryToken = try #require(d.historyStore.snapshot().latestWrites[first.id])
    let retriedVersion = first
    first.review = "Newer evidence submitted after the retry"
    d.recordAttempt(first)
    let newestToken = try #require(d.historyStore.snapshot().latestWrites[first.id])
    #expect(retryToken != newestToken)

    probe.release(2)
    try await waitForJournalFixture {
        probe.openedCount == 4 && reports.contains { $0.token == retryToken }
    }
    let secondFile = d.journalDirectory.appendingPathComponent(second.id.uuidString + ".json")
    let firstFile = d.journalDirectory.appendingPathComponent(first.id.uuidString + ".json")
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: secondFile)) == second)
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: firstFile)) == retriedVersion)
    let duringNewerWrite = d.historyStore.snapshot()
    #expect(duringNewerWrite.latestWrites[first.id] == newestToken)
    #expect(duringNewerWrite.pendingWrites[first.id] == newestToken && duringNewerWrite.failedWrites.contains(first.id))
    #expect(d.historyStore.unsavedStatus == .saving)

    probe.release(4)
    await d.historyStore.waitForWrites()
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: firstFile)) == first)
    #expect(d.historyStore.unsavedStatus == nil && d.historyProblem == nil)
}

@Test @MainActor func liveFailureDuringDemoCannotRetryOrSaveDemoEvidence() async throws {
    let probe = RetryJournalProbe(failOpen: [1])
    let f = try AsyncJournalFixture(journalTestHook: probe.check)
    defer { probe.releaseAll(); f.cleanup() }
    let d = f.director
    let live = retryFixtureRecord(f, title: "Live before demo")
    d.captureAttemptOrigin(live)
    d.recordAttempt(live)
    try await waitForJournalFixture { f.gate.entered }

    f.camera.startDemo()
    try #require(f.camera.demo)
    try d.setTakeFlag(true, takeID: live.id)
    let demo = retryFixtureRecord(f, title: "Temporary demo")
    d.captureAttemptOrigin(demo)
    d.recordAttempt(demo)
    f.gate.release()
    await d.historyStore.waitForWrites()
    #expect(d.hasFailedTakeLogsToRetry && !d.canRetryFailedTakeLogs)
    #expect(d.retryFailedTakeLogs() == 0 && probe.openedCount == 1)
    #expect(d.shotHistory.contains { $0.id == demo.id })
    #expect(d.shotHistory.first { $0.id == live.id }?.flagged == true)

    f.camera.disconnect()
    #expect(d.restoreDemoIfNeeded() && d.canRetryFailedTakeLogs)
    #expect(!d.shotHistory.contains { $0.id == demo.id })
    #expect(d.shotHistory.first { $0.id == live.id }?.flagged == false)
    #expect(d.retryFailedTakeLogs() == 1)
    await d.historyStore.waitForWrites()
    let liveFile = d.journalDirectory.appendingPathComponent(live.id.uuidString + ".json")
    let demoFile = d.journalDirectory.appendingPathComponent(demo.id.uuidString + ".json")
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: liveFile)) == live)
    #expect(!FileManager.default.fileExists(atPath: demoFile.path))
    #expect(d.historyStore.unsavedStatus == nil)
}

@Test @MainActor func liveRetryFinishingDuringDemoPreservesBothHistories() async throws {
    let probe = RetryJournalProbe(failOpen: [1], holdOpen: [2])
    let f = try AsyncJournalFixture(journalTestHook: probe.check)
    defer { probe.releaseAll(); f.cleanup() }
    f.gate.release()
    let d = f.director
    let live = retryFixtureRecord(f, title: "Retry before demo")
    d.captureAttemptOrigin(live)
    d.recordAttempt(live)
    await d.historyStore.waitForWrites()
    #expect(d.retryFailedTakeLogs() == 1)
    try await waitForJournalFixture { probe.openedCount == 2 }

    f.camera.startDemo()
    try #require(f.camera.demo)
    try d.setTakeFlag(true, takeID: live.id)
    let demo = retryFixtureRecord(f, title: "Demo while retrying")
    d.captureAttemptOrigin(demo)
    d.recordAttempt(demo)
    probe.release(2)
    await d.historyStore.waitForWrites()
    #expect(d.historyStore.unsavedStatus == nil && d.shotHistory.contains { $0.id == demo.id })
    #expect(d.shotHistory.first { $0.id == live.id }?.flagged == true)

    f.camera.disconnect()
    #expect(d.restoreDemoIfNeeded())
    #expect(!d.shotHistory.contains { $0.id == demo.id })
    #expect(d.shotHistory.first { $0.id == live.id }?.flagged == false)
    #expect(d.historyStore.unsavedStatus == nil && d.historyProblem == nil)
    let liveFile = d.journalDirectory.appendingPathComponent(live.id.uuidString + ".json")
    let demoFile = d.journalDirectory.appendingPathComponent(demo.id.uuidString + ".json")
    #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: liveFile)) == live)
    #expect(!FileManager.default.fileExists(atPath: demoFile.path))
}

@Test @MainActor func explicitRetryDoesNotOverwriteAConflictingTakeLog() async throws {
    let f = try AsyncJournalFixture()
    defer { f.cleanup() }
    f.gate.release()
    let d = f.director
    var record = retryFixtureRecord(f, title: "Conflict")
    d.captureAttemptOrigin(record)
    d.recordAttempt(record)
    await d.historyStore.waitForWrites()
    let file = d.journalDirectory.appendingPathComponent(record.id.uuidString + ".json")
    var outside = record
    outside.review = "A different writer's evidence"
    let outsideBytes = try JSONEncoder().encode(outside)
    try outsideBytes.write(to: file) // Only the uniquely created test fixture.

    record.review = "Local update must not replace that evidence"
    d.recordAttempt(record)
    await d.historyStore.waitForWrites()
    #expect(d.canRetryFailedTakeLogs && d.historyProblem?.contains("changed outside this window") == true)
    #expect(d.retryFailedTakeLogs() == 1)
    await d.historyStore.waitForWrites()
    #expect(try Data(contentsOf: file) == outsideBytes)
    #expect(d.historyStore.unsavedStatus == .needsAttention && d.canRetryFailedTakeLogs)
    #expect(d.historyProblem?.contains("changed outside this window") == true)
    #expect(d.shotHistory.first?.record == record)
}

@Test @MainActor func explicitRetryCannotBypassUncertainWriteQuarantine() async throws {
    let probe = RetryJournalProbe(failAfterCommit: [1])
    let f = try AsyncJournalFixture(journalTestHook: probe.check)
    defer { probe.releaseAll(); f.cleanup() }
    f.gate.release()
    let d = f.director
    var record = retryFixtureRecord(f, title: "Uncertain commit")
    d.captureAttemptOrigin(record)
    d.recordAttempt(record)
    await d.historyStore.waitForWrites()
    let file = d.journalDirectory.appendingPathComponent(record.id.uuidString + ".json")
    let uncertainBytes = try Data(contentsOf: file)
    #expect(d.historyProblem?.contains("The take log may have changed while saving") == true)
    #expect(d.canRetryFailedTakeLogs && d.retryFailedTakeLogs() == 1)
    await d.historyStore.waitForWrites()
    #expect(probe.openedCount == 1) // The journal rejected it before reopening storage.
    #expect(try Data(contentsOf: file) == uncertainBytes)
    #expect(d.historyProblem?.contains("Inspect the local take history") == true)
    #expect(d.historyStore.unsavedStatus == .needsAttention)

    record.review = "A newer observation must remain in memory"
    d.recordAttempt(record)
    await d.historyStore.waitForWrites()
    #expect(probe.openedCount == 1 && d.shotHistory.first?.record == record)
    #expect(try Data(contentsOf: file) == uncertainBytes)
    #expect(d.historyProblem?.contains("The take log may have changed while saving") == true)
}

@Test @MainActor func retryBatchesGiveOtherFailedLogsATurn() async throws {
    let probe = RetryJournalProbe(failOpen: Set(1...ShotHistoryStore.explicitRetryLimit))
    let f = try AsyncJournalFixture(journalTestHook: probe.check)
    defer { probe.releaseAll(); f.cleanup() }
    f.gate.release()
    let d = f.director
    let records = (0..<20).map { retryFixtureRecord(f, title: "Failure \($0)") }
    for record in records {
        d.historyStore.record(record, persist: true, writer: { _ in throw CameraError("Temporary failure") })
    }
    d.publishShotHistory()

    #expect(d.retryFailedTakeLogs() == ShotHistoryStore.explicitRetryLimit)
    await d.historyStore.waitForWrites()
    #expect(probe.openedCount == 16 && d.historyStore.snapshot().failedWrites.count == 20)
    // The persistent first batch does not starve the four untried IDs.
    #expect(d.retryFailedTakeLogs() == 4)
    await d.historyStore.waitForWrites()
    #expect(probe.openedCount == 20 && d.historyStore.snapshot().failedWrites.count == 16)
    #expect(d.retryFailedTakeLogs() == 16)
    await d.historyStore.waitForWrites()
    #expect(probe.openedCount == 36 && d.historyStore.unsavedStatus == nil)
    for record in records {
        let file = d.journalDirectory.appendingPathComponent(record.id.uuidString + ".json")
        #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: file)) == record)
    }
}

@Test @MainActor func retryBatchDefersToAutomaticFullQueueRecovery() async throws {
    let f = try AsyncJournalFixture(queueLimit: 1)
    defer { f.cleanup() }
    let d = f.director
    let records = (0..<3).map { retryFixtureRecord(f, title: "Queue \($0)") }
    for record in records {
        d.historyStore.record(record, persist: true, writer: { _ in throw CameraError("Temporary failure") })
    }
    d.publishShotHistory()
    // One retry is accepted and the next becomes the newest dirty snapshot.
    #expect(d.retryFailedTakeLogs() == 2)
    try await waitForJournalFixture { f.gate.entered }
    let full = d.historyStore.snapshot()
    #expect(full.pendingWrites.count == 1 && full.dirtyWrites.count == 1)
    #expect(d.historyStore.unsavedStatus == .needsAttention && !d.hasFailedTakeLogsToRetry)
    #expect(d.retryFailedTakeLogs() == 0)

    f.gate.release()
    await d.historyStore.waitForWrites()
    #expect(d.historyStore.snapshot().failedWrites.count == 1 && d.canRetryFailedTakeLogs)
    #expect(d.retryFailedTakeLogs() == 1)
    await d.historyStore.waitForWrites()
    #expect(d.historyStore.unsavedStatus == nil && d.historyProblem == nil)
    for record in records {
        let file = d.journalDirectory.appendingPathComponent(record.id.uuidString + ".json")
        #expect(try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: file)) == record)
    }
}

@Test @MainActor func quittingWithUnsavedTakeLogsRequiresAnExplicitCurrentOverride() async throws {
    let f = try AsyncJournalFixture(queueLimit: 1)
    defer { f.cleanup() }
    let d = f.director
    let lifecycle = TetherLifecycle()
    lifecycle.director = d
    var prompts: [ShotHistoryStore.UnsavedStatus] = []
    let noRisk = lifecycle.mayQuitWithUnsavedTakeHistory { status in
        prompts.append(status)
        return false
    }
    #expect(noRisk && prompts.isEmpty)

    let session = f.camera.sessionID
    let route = RecordingRoute(destination: .card, camera: session, recorder: session, format: "", since: nil)
    var record = TakeCoordinator(route: route, owner: .manual, shotID: nil, title: "Pending").record
    d.captureAttemptOrigin(record)
    d.recordAttempt(record)
    try await waitForJournalFixture { f.gate.entered }
    let saving = try #require(lifecycle.takeHistoryQuitRisk())
    #expect(saving.status == .saving && saving.status.activityMessage.contains("Keep FX3 Director open"))
    let keepOpen = lifecycle.mayQuitWithUnsavedTakeHistory { status in
        prompts.append(status)
        return false
    }
    #expect(!keepOpen && prompts == [.saving])
    let quitAnyway = lifecycle.mayQuitWithUnsavedTakeHistory { status in
        prompts.append(status)
        return true
    }
    #expect(quitAnyway && prompts == [.saving, .saving])
    let sameApprovedRisk = lifecycle.mayQuitWithUnsavedTakeHistory(approved: saving) { _ in
        Issue.record("An unchanged, explicitly approved quit risk should not prompt twice")
        return false
    }
    #expect(sameApprovedRisk)

    // Simulate another event while the alert's nested run loop is open. The
    // held worker forces it into the full-queue retry path, so the changed
    // status and snapshot both require a new confirmation.
    var confirmationStates: [ShotHistoryStore.UnsavedStatus] = []
    let decision = lifecycle.confirmCurrentTakeHistoryRisk { status in
        confirmationStates.append(status)
        if confirmationStates.count == 1 {
            record.review = "A newer local update"
            d.recordAttempt(record)
        }
        return true
    }
    let newer = try #require(lifecycle.takeHistoryQuitRisk())
    #expect(decision.allowed && decision.approved == newer)
    #expect(confirmationStates == [.saving, .needsAttention])
    #expect(newer.revision != saving.revision && newer.status == .needsAttention)
    let rejectNewer = lifecycle.mayQuitWithUnsavedTakeHistory(approved: saving) { status in
        prompts.append(status)
        return false
    }
    #expect(!rejectNewer && prompts.last == .needsAttention)
    let priorStatus = TetherLifecycle.TakeHistoryQuitRisk(revision: newer.revision, status: .saving)
    let rejectChangedStatus = lifecycle.mayQuitWithUnsavedTakeHistory(approved: priorStatus) { _ in false }
    #expect(!rejectChangedStatus)

    f.gate.release()
    await d.historyStore.waitForWrites()
    #expect(d.historyStore.unsavedStatus == nil && lifecycle.takeHistoryQuitRisk() == nil)
    let drained = lifecycle.mayQuitWithUnsavedTakeHistory { _ in
        Issue.record("A drained journal should not request a quit override")
        return false
    }
    #expect(drained)

    // A completed worker failure is still unsaved even with no work pending.
    d.historyStore.record(record, persist: true, writer: { _ in throw CameraError("Storage unavailable") })
    let failed = try #require(lifecycle.takeHistoryQuitRisk())
    #expect(failed.status == .needsAttention && failed.status.quitExplanation.contains("could not be saved"))
    let rejectFailure = lifecycle.mayQuitWithUnsavedTakeHistory { _ in false }
    #expect(!rejectFailure)
    d.historyStore.record(record, persist: true, writer: { _ in })
    #expect(d.historyStore.unsavedStatus == nil && lifecycle.takeHistoryQuitRisk() == nil)
}

@Test @MainActor func anotherJournalFailureInvalidatesAnApprovedAttentionRisk() async throws {
    let probe = RetryJournalProbe(failOpen: [1, 2], holdOpen: [2])
    let f = try AsyncJournalFixture(journalTestHook: probe.check)
    defer { probe.releaseAll(); f.cleanup() }
    f.gate.release()
    let d = f.director
    let lifecycle = TetherLifecycle()
    lifecycle.director = d
    let first = retryFixtureRecord(f, title: "First failed log")
    let second = retryFixtureRecord(f, title: "Second pending log")
    d.recordAttempt(first)
    await d.historyStore.waitForJournalWrites()
    #expect(d.historyStore.unsavedStatus == .needsAttention)
    d.recordAttempt(second)
    try await waitForJournalFixture { probe.openedCount == 2 }
    let before = try #require(lifecycle.takeHistoryQuitRisk())
    #expect(before.status == .needsAttention)
    let approval = lifecycle.confirmCurrentTakeHistoryRisk { _ in true }
    #expect(approval.allowed && approval.approved == before)

    probe.release(2)
    await d.historyStore.waitForJournalWrites()
    let after = try #require(lifecycle.takeHistoryQuitRisk())
    #expect(after.status == .needsAttention && after.revision != before.revision)
    let reconfirmation = lifecycle.confirmCurrentTakeHistoryRisk(startingWith: approval.approved) { _ in false }
    #expect(!reconfirmation.allowed)
}

@Test @MainActor func staleJournalAcknowledgementsCannotClearNewerFailures() throws {
    let root = TestScratch.parent.appendingPathComponent("AsyncTakeJournal-state-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ShotHistoryStore(directory: root, journal: TakeJournal(directory: root), enabled: false)
    let session = UUID()
    let route = RecordingRoute(destination: .card, camera: session, recorder: session, format: "", since: nil)
    let record = TakeCoordinator(route: route, owner: .manual, shotID: nil, title: "Fixture").record

    store.record(record, persist: true, writer: { _ in throw CameraError("Old failure") })
    let old = try #require(store.snapshot().latestWrites[record.id])
    store.record(record, persist: true, writer: { _ in throw CameraError("New failure") })
    let current = try #require(store.snapshot().latestWrites[record.id])
    #expect(old != current && store.problem?.contains("New failure") == true)
    store.apply(.init(id: record.id, token: old, result: .saved, cleanupProblem: nil))
    #expect(store.recordsIncomplete && store.problem?.contains("New failure") == true)
    let uncertain = TakeJournal.WriteMayHaveChanged()
    store.apply(.init(id: record.id, token: old, result: TakeJournalWriteReport.failure(uncertain),
                      cleanupProblem: TakeJournal.cleanupWarning))
    store.record(record, persist: true, writer: { _ in })
    #expect(store.recordsIncomplete && store.problem?.contains("take log may have changed") == true)
    #expect(store.problem?.contains(TakeJournal.cleanupWarning) == true)
    #expect(store.problem?.contains("New failure") == false)
}
