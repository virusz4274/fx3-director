import Darwin
import Foundation
import StudioCore
import Testing
@testable import FX3Director

@MainActor private final class IntegrityRequests {
    var commands: [String] = []
}

/// Only unique temporary files, isolated defaults and a non-networking OBS stub.
@MainActor private final class IntegrityFixture {
    let root = TestScratch.parent.appendingPathComponent("AttemptIntegrity-\(UUID())", isDirectory: true)
    let suite = "AttemptIntegrity.\(UUID())"
    let requests = IntegrityRequests()
    var histories: [ShotHistoryStore] = []
    var defaults: UserDefaults { UserDefaults(suiteName: suite)! }
    var script: URL { root.appendingPathComponent("script.json") }
    var takes: URL { root.appendingPathComponent("Takes", isDirectory: true) }
    var flags: URL { root.appendingPathComponent("take-flags.v1.json") }

    init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }

    func director(journalTestHook: ((TakeJournal.WriteStage) throws -> Void)? = nil) -> Director {
        let frames = FrameStore(), requests = requests
        let camera = Camera(frames: frames)
        camera.wantsLiveView = false
        let obs = OBS(transport: { name, _ in
            requests.commands.append(name)
            throw CameraError("Unexpected OBS command in integrity fixture")
        })
        let director = Director(camera: camera, frames: frames, obs: obs, defaults: defaults, directory: root,
                                journalTestHook: journalTestHook)
        director.speak = false
        histories.append(director.historyStore)
        return director
    }

    func clean() {
        defaults.removePersistentDomain(forName: suite)
        guard histories.allSatisfy(\.isIdleForTests) else { return }
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor private func integrityShot(_ d: Director, legacyCount: Int = 0) -> UUID {
    var shot = Shot(title: "Opening", line: "", framing: "", light: "", seconds: 3)
    shot.takes = legacyCount
    d.script = Script(title: "Plan", look: "", shots: [shot])
    return shot.id
}

/// Drive only the value-type coordinator and temporary journal; no hardware.
@MainActor private func reservedRecording(_ d: Director, shotID: UUID) throws -> TakeCoordinator {
    let ledger = try #require(try d.prepareTakeLedger(for: shotID))
    let session = d.camera.sessionID, start = Date(timeIntervalSince1970: 2_000)
    func route(_ since: Date?) -> RecordingRoute {
        .init(destination: .card, camera: session, recorder: session, format: "", since: since)
    }
    var take = TakeCoordinator(route: route(nil), owner: .manual, shotID: shotID, title: "Opening", shotLedgerID: ledger)
    d.captureAttemptOrigin(take.record)
    _ = try take.arm(current: route(nil), cancelled: false)
    try d.reserveAttempt(take.record)
    d.recordAttempt(take.record)
    try take.confirm(route(start), at: start, offset: nil)
    d.recordAttempt(take.record)
    return take
}

private func stoppedRecording(_ recording: TakeCoordinator) throws -> TakeCoordinator {
    var take = recording
    let start = try #require(take.record.started)
    let rolling = RecordingRoute(destination: .card, camera: take.route.camera, recorder: take.route.recorder,
                                 format: "", since: start)
    let idle = RecordingRoute(destination: .card, camera: take.route.camera, recorder: take.route.recorder,
                              format: "", since: nil)
    _ = try take.requestStop(rolling, at: start.addingTimeInterval(3), explicit: true)
    try take.confirmStop(idle, at: start.addingTimeInterval(3))
    return take
}

@Test @MainActor func staleJournalAndSuccessfulAggregateDoNotDoubleCountAfterReopen() async throws {
    let f = try IntegrityFixture()
    defer { f.clean() }
    let d = f.director(), shotID = integrityShot(d, legacyCount: 3)
    let recording = try reservedRecording(d, shotID: shotID)
    await d.historyStore.waitForWrites()
    let file = f.takes.appendingPathComponent(recording.record.id.uuidString + ".json")
    let stale = try Data(contentsOf: file) + Data("\n".utf8)
    try stale.write(to: file) // An external edit makes the final journal CAS fail.
    let stopped = try stoppedRecording(recording)
    d.recordAttempt(stopped.record)
    d.countCompletedTake(stopped)
    await d.historyStore.waitForWrites()
    #expect(d.shot?.takes == 4 && d.historyProblem != nil)
    #expect(try Data(contentsOf: file) == stale)
    let reopened = f.director()
    #expect(reopened.shot?.takes == 4 && reopened.takeCount(for: shotID) == 4)
    #expect(reopened.attempts(for: shotID).first?.outcome == .unknown)
    #expect(reopened.takeCountIsUncertain(for: shotID))
    #expect(ShotChecklistRowState.rows(for: reopened)[0].attemptCount == "Attempt count uncertain")
    #expect(try Data(contentsOf: file) == stale && f.requests.commands.isEmpty)
}

@Test @MainActor func successfulJournalAndFailedAggregateKeepOldBaselineAfterReopen() async throws {
    let f = try IntegrityFixture()
    defer { f.clean() }
    let d = f.director(), shotID = integrityShot(d, legacyCount: 3)
    let recording = try reservedRecording(d, shotID: shotID)
    try d.setTakeFlag(true, takeID: recording.record.id)
    await d.historyStore.waitForFlagWrites()
    let flagBytes = try Data(contentsOf: f.flags)
    let stopped = try stoppedRecording(recording)
    d.recordAttempt(stopped.record)
    await d.historyStore.waitForWrites()
    let file = f.takes.appendingPathComponent(stopped.record.id.uuidString + ".json")
    let finalLog = try Data(contentsOf: file)
    let external = try Data(contentsOf: f.script) + Data("\n".utf8)
    try external.write(to: f.script)
    d.countCompletedTake(stopped) // Script CAS fails; its legacy count stays 3.
    #expect(d.scriptUnreadable && d.shot?.takes == 3)
    let reopened = f.director()
    #expect(reopened.shot?.takes == 3 && reopened.takeCount(for: shotID) == 4)
    #expect(!reopened.takeCountIsUncertain(for: shotID))
    #expect(reopened.attempts(for: shotID).first?.outcome == .stopped)
    #expect(reopened.attempts(for: shotID).first?.flagged == true)
    #expect(try Data(contentsOf: f.flags) == flagBytes)
    #expect(try Data(contentsOf: f.script) == external)
    #expect(try Data(contentsOf: file) == finalLog && f.requests.commands.isEmpty)
}

@Test @MainActor func missingJournalShowsReservedAttemptAsUnknownWithoutFabricatingRecord() async throws {
    let f = try IntegrityFixture()
    defer { f.clean() }
    let d = f.director(), shotID = integrityShot(d)
    let ledger = try #require(try d.prepareTakeLedger(for: shotID))
    let route = RecordingRoute(destination: .card, camera: d.camera.sessionID, recorder: d.camera.sessionID,
                               format: "", since: nil)
    var take = TakeCoordinator(route: route, owner: .manual, shotID: shotID, title: "Opening", shotLedgerID: ledger)
    d.captureAttemptOrigin(take.record)
    _ = try take.arm(current: route, cancelled: false)
    try d.reserveAttempt(take.record)
    let other = f.root.appendingPathComponent("other", isDirectory: true)
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
    let sentinel = other.appendingPathComponent("sentinel")
    try Data("untouched".utf8).write(to: sentinel)
    try FileManager.default.createSymbolicLink(at: f.takes, withDestinationURL: other)
    d.recordAttempt(take.record) // The journal write fails without following the link.
    await d.historyStore.waitForWrites()
    let reopened = f.director()
    #expect(reopened.attempts(for: shotID).isEmpty)
    #expect(reopened.reservedUnloggedAttemptCount(for: shotID) == 1)
    // A reservation is not an old aggregate take; the disclosure has a
    // separate explanation for its missing, unknown-outcome journal.
    #expect(reopened.legacyUnloggedTakeCount(for: shotID) == 0)
    #expect(reopened.takeCount(for: shotID) == 1 && reopened.takeCountIsUncertain(for: shotID))
    #expect(ShotChecklistRowState.rows(for: reopened)[0].attemptCount == "Attempt count uncertain")
    #expect(try Data(contentsOf: sentinel) == Data("untouched".utf8))
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: f.takes.path) == other.path)
    #expect(f.requests.commands.isEmpty)
}

@Test @MainActor func idlessLegacyScriptConflictNeverStartsARecorder() throws {
    let f = try IntegrityFixture()
    defer { f.clean() }
    let old = Data(#"{"title":"Old","look":"","shots":[{"title":"A","line":"","framing":"","light":"","seconds":3}]}"#.utf8)
    try old.write(to: f.script)
    let d = f.director(), temporaryID = try #require(d.shot?.id)
    let external = old + Data("\n".utf8)
    try external.write(to: f.script)
    d.obs.state = .ready
    d.preferOBS = true
    d.toggleRecord() // The ledger/identity save conflicts before the job starts.
    #expect(d.scriptUnreadable && d.task == nil && f.requests.commands.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: f.takes.path))
    #expect(try Data(contentsOf: f.script) == external)
    let reopened = f.director()
    #expect(reopened.shot?.id != temporaryID) // The failed transient ID was never journaled.
}

@Test @MainActor func idlessLegacyScriptPersistsIdentityBeforeItsFirstAttempt() async throws {
    let f = try IntegrityFixture()
    defer { f.clean() }
    let old = Data(#"{"title":"Old","look":"","shots":[{"title":"A","line":"","framing":"","light":"","seconds":3}]}"#.utf8)
    try old.write(to: f.script)
    let d = f.director(), shotID = try #require(d.shot?.id)
    let recording = try reservedRecording(d, shotID: shotID)
    let saved = try JSONDecoder().decode(Script.self, from: Data(contentsOf: f.script))
    #expect(saved.shots.first?.id == shotID)
    #expect(saved.shots.first?.takeLedger?.attempts.map(\.id) == [recording.record.id])
    await d.historyStore.waitForWrites()
    let reopened = f.director()
    #expect(reopened.shot?.id == shotID)
    #expect(reopened.attempts(for: shotID).first?.id == recording.record.id)
    #expect(reopened.takeCount(for: shotID) == 1 && f.requests.commands.isEmpty)
}

@Test @MainActor func ledgerLimitRejectsNewReservationsAndOversizedArchives() throws {
    let f = try IntegrityFixture()
    defer { f.clean() }
    var shot = Shot(title: "Full", line: "", framing: "", light: "", seconds: 3)
    var ledger = ShotTakeLedger(legacyCount: 0)
    ledger.attempts = (0..<Director.maximumLedgerEntries).map { _ in
        ShotTakeLedger.Entry(id: UUID(), includedInAggregate: false)
    }
    shot.takeLedger = ledger
    var script = Script(title: "Plan", look: "", shots: [shot], selectedShotID: shot.id)
    let full = try JSONEncoder().encode(script)
    try full.write(to: f.script)
    let d = f.director()
    let generation = try #require(try d.prepareTakeLedger(for: shot.id))
    let route = RecordingRoute(destination: .obs, camera: d.camera.sessionID, recorder: d.obs.sessionID,
                               format: d.obs.format.rawValue, since: nil)
    let next = TakeCoordinator(route: route, owner: .manual, shotID: shot.id, title: shot.title,
                               shotLedgerID: generation)
    #expect(throws: ShotPlanError.self) { try d.reserveAttempt(next.record) }
    #expect(try Data(contentsOf: f.script) == full)
    #expect(!FileManager.default.fileExists(atPath: f.takes.path) && f.requests.commands.isEmpty)

    // An externally supplied ledger one entry above the bound is not adopted
    // or rewritten, even though its script file is under the byte limit.
    ledger.attempts.append(.init(id: UUID(), includedInAggregate: false))
    script.shots[0].takeLedger = ledger
    let oversized = try JSONEncoder().encode(script)
    #expect(oversized.count < Director.maximumScriptBytes)
    try oversized.write(to: f.script)
    let blocked = f.director()
    #expect(blocked.scriptUnreadable && blocked.script == nil)
    blocked.save()
    #expect(try Data(contentsOf: f.script) == oversized && f.requests.commands.isEmpty)
}

@Test @MainActor func duplicateLedgerIdentitiesLeaveTheScriptUntouched() throws {
    let f = try IntegrityFixture()
    defer { f.clean() }
    let duplicate = UUID()
    var first = Shot(title: "First", line: "", framing: "", light: "", seconds: 3)
    var second = Shot(title: "Second", line: "", framing: "", light: "", seconds: 3)
    var firstLedger = ShotTakeLedger(legacyCount: 0), secondLedger = ShotTakeLedger(legacyCount: 0)
    firstLedger.attempts = [.init(id: duplicate, includedInAggregate: false)]
    secondLedger.attempts = [.init(id: duplicate, includedInAggregate: false)]
    first.takeLedger = firstLedger; second.takeLedger = secondLedger
    let bytes = try JSONEncoder().encode(Script(title: "Plan", look: "", shots: [first, second]))
    try bytes.write(to: f.script)
    let d = f.director()
    #expect(d.scriptUnreadable && d.script == nil)
    d.save()
    #expect(try Data(contentsOf: f.script) == bytes && f.requests.commands.isEmpty)
}

@Test @MainActor func failedReservationSendsNoOBSCommand() async throws {
    let f = try IntegrityFixture()
    defer { f.clean() }
    let d = f.director(), shotID = integrityShot(d)
    let ledger = try #require(try d.prepareTakeLedger(for: shotID))
    d.obs.state = .ready
    d.preferOBS = true
    let route = RecordingRoute(destination: .obs, camera: d.camera.sessionID, recorder: d.obs.sessionID,
                               format: d.obs.format.rawValue, since: nil)
    let take = TakeCoordinator(route: route, owner: .manual, shotID: shotID, title: "A", shotLedgerID: ledger)
    d.captureAttemptOrigin(take.record)
    let external = try Data(contentsOf: f.script) + Data("\n".utf8)
    try external.write(to: f.script)
    await #expect(throws: (any Error).self) { try await d.arm(take) }
    #expect(f.requests.commands.isEmpty && !FileManager.default.fileExists(atPath: f.takes.path))
    #expect(try Data(contentsOf: f.script) == external)
}

@Test @MainActor func liveCallbackDuringDemoUpdatesLiveSnapshotAndLateDemoCallbackIsDiscarded() async throws {
    let f = try IntegrityFixture()
    defer { f.clean() }
    let d = f.director(), shotID = integrityShot(d)
    let live = try reservedRecording(d, shotID: shotID)
    try d.setTakeFlag(true, takeID: live.record.id)
    await d.historyStore.waitForFlagWrites()
    let flags = try Data(contentsOf: f.flags)
    d.camera.startDemo()
    try d.setTakeFlag(false, takeID: live.record.id) // Temporary demo-only flag.
    let stopped = try stoppedRecording(live)
    d.recordAttempt(stopped.record)
    d.countCompletedTake(stopped)
    await d.historyStore.waitForWrites()
    #expect(d.attempts(for: shotID).first?.flagged == false)
    #expect(try Data(contentsOf: f.flags) == flags)
    d.camera.disconnect()
    #expect(d.restoreDemoIfNeeded())
    #expect(d.shot?.takes == 1 && d.attempts(for: shotID).first?.outcome == .stopped)
    #expect(d.attempts(for: shotID).first?.flagged == true)
    let reopened = f.director()
    #expect(reopened.shot?.takes == 1 && reopened.attempts(for: shotID).first?.outcome == .stopped)

    d.camera.startDemo()
    let route = RecordingRoute(destination: .card, camera: d.camera.sessionID, recorder: d.camera.sessionID,
                               format: "", since: nil)
    let demo = TakeCoordinator(route: route, owner: .manual, shotID: shotID, title: "Demo")
    d.captureAttemptOrigin(demo.record) // No callback until after leaving demo.
    d.camera.disconnect()
    d.recordAttempt(demo.record)
    #expect(!FileManager.default.fileExists(atPath: f.takes.appendingPathComponent(demo.record.id.uuidString + ".json").path))
    #expect(try Data(contentsOf: f.flags) == flags && f.requests.commands.isEmpty)
}

@Test @MainActor func liveCompletionDuringDemoPreservesThePreviouslySelectedShot() async throws {
    let f = try IntegrityFixture()
    defer { f.clean() }
    let d = f.director(), firstID = integrityShot(d)
    let second = Shot(title: "Second", line: "", framing: "", light: "", seconds: 3)
    d.script?.shots.append(second)
    let live = try reservedRecording(d, shotID: firstID)
    d.shotIndex = 1 // Autosave updates the archive even if Script's field is stale.
    #expect(try JSONDecoder().decode(Script.self, from: Data(contentsOf: f.script)).selectedShotID == second.id)
    d.camera.startDemo()
    try #require(d.camera.demo)
    let stopped = try stoppedRecording(live)
    d.recordAttempt(stopped.record)
    d.countCompletedTake(stopped)
    await d.historyStore.waitForWrites()
    d.camera.disconnect()
    #expect(d.restoreDemoIfNeeded())
    #expect(d.shot?.id == second.id && d.script?.shots.first?.takes == 1)
    let reopened = f.director()
    #expect(reopened.shot?.id == second.id && reopened.script?.shots.first?.takes == 1)
    #expect(reopened.attempts(for: firstID).first?.outcome == .stopped && f.requests.commands.isEmpty)
}

@Test @MainActor func lateCallbackFromEarlierDemoDoesNotEnterANewDemoSession() throws {
    let f = try IntegrityFixture()
    defer { f.clean() }
    let d = f.director(), shotID = integrityShot(d)
    let original = try Data(contentsOf: f.script)
    d.camera.startDemo()
    try #require(d.camera.demo)
    let firstSession = d.camera.sessionID
    let idle = RecordingRoute(destination: .card, camera: firstSession, recorder: firstSession, format: "", since: nil)
    let began = Date(timeIntervalSince1970: 3_000)
    let rolling = RecordingRoute(destination: .card, camera: firstSession, recorder: firstSession, format: "", since: began)
    var old = TakeCoordinator(route: idle, owner: .manual, shotID: shotID, title: "Old demo")
    d.captureAttemptOrigin(old.record)
    _ = try old.arm(current: idle, cancelled: false)
    try old.confirm(rolling, at: began, offset: nil)
    let finished = try stoppedRecording(old)

    d.camera.disconnect()
    d.camera.startDemo()
    try #require(d.camera.demo && d.camera.sessionID != firstSession)
    d.recordAttempt(finished.record)
    d.countCompletedTake(finished)
    d.recordReview(Review(keep: true, note: "Old demo review", fixes: []), for: finished.record)
    #expect(d.attempts(for: shotID).isEmpty && d.shot?.takes == 0)
    #expect(!d.notes.contains { $0.text == "Old demo review" })
    #expect(try Data(contentsOf: f.script) == original)
    #expect(!FileManager.default.fileExists(atPath: f.takes.path) && f.requests.commands.isEmpty)
    d.camera.disconnect()
}

@Test @MainActor func transientJournalWarningClearsAfterSuccessfulRetryAndSnapshotRestore() throws {
    let f = try IntegrityFixture()
    defer { f.clean() }
    let store = ShotHistoryStore(directory: f.root, journal: TakeJournal(directory: f.root), enabled: false)
    let session = UUID()
    let route = RecordingRoute(destination: .card, camera: session, recorder: session, format: "", since: nil)
    let record = TakeCoordinator(route: route, owner: .manual, shotID: UUID(), title: "A").record
    var liveSnapshot = store.snapshot()
    store.record(record, persist: true, writer: { _ in throw CameraError("Temporary journal failure.") })
    store.copyRecord(record.id, into: &liveSnapshot)
    store.restore(liveSnapshot)
    #expect(store.recordsIncomplete)
    #expect(store.problem?.contains("Temporary journal failure.") == true)
    #expect(store.problem?.contains(ShotHistoryStore.unverifiedUpdateMessage) == true)

    store.record(record, persist: true, writer: { _ in })
    store.copyRecord(record.id, into: &liveSnapshot)
    store.restore(liveSnapshot)
    #expect(!store.recordsIncomplete && store.problem == nil)
    #expect(store.attempts.first?.id == record.id)
}

@Test @MainActor func movedJournalWriteReportsRecoveryGuidanceAndKeepsFailureTracking() throws {
    let f = try IntegrityFixture()
    defer { f.clean() }
    let store = ShotHistoryStore(directory: f.root, journal: TakeJournal(directory: f.root), enabled: false)
    let session = UUID()
    let route = RecordingRoute(destination: .card, camera: session, recorder: session, format: "", since: nil)
    let record = TakeCoordinator(route: route, owner: .manual, shotID: UUID(), title: "A").record
    store.record(record, persist: true, writer: { _ in throw TakeJournal.DirectoryChangedAfterWrite() })
    #expect(store.recordsIncomplete)
    #expect(store.problem?.contains("Check the original folder for the updated take log") == true)
    #expect(store.attempts.first?.id == record.id)
    store.record(record, persist: true, writer: { _ in throw CameraError("Temporary journal failure.") })
    #expect(store.problem?.contains("Temporary journal failure.") == true)
    store.record(record, persist: true, writer: { _ in })
    #expect(store.problem?.contains("Check the original folder") == true)
    #expect(store.problem?.contains("Temporary journal failure.") == false)
    #expect(store.recordsIncomplete)
}

@Test @MainActor func unverifiedJournalWriteKeepsItsLocalizedRecoveryGuidance() throws {
    let f = try IntegrityFixture()
    defer { f.clean() }
    let store = ShotHistoryStore(directory: f.root, journal: TakeJournal(directory: f.root), enabled: false)
    let session = UUID()
    let route = RecordingRoute(destination: .card, camera: session, recorder: session, format: "", since: nil)
    let record = TakeCoordinator(route: route, owner: .manual, shotID: UUID(), title: "A").record
    var liveSnapshot = store.snapshot()
    store.record(record, persist: true, writer: { _ in throw TakeJournal.WriteMayHaveChanged() })
    store.copyRecord(record.id, into: &liveSnapshot)
    store.restore(liveSnapshot) // The same warning must survive a demo snapshot restore.
    #expect(store.recordsIncomplete)
    #expect(store.problem?.contains("The take log may have changed while saving") == true)
    #expect(store.problem?.contains("Inspect the local take history") == true)
    #expect(store.attempts.first?.id == record.id)
    store.record(record, persist: true, writer: { _ in throw CameraError("Temporary journal failure.") })
    #expect(store.problem?.contains("Temporary journal failure.") == true)
    store.record(record, persist: true, writer: { _ in })
    #expect(store.recordsIncomplete)
    #expect(store.problem?.contains("Inspect the local take history") == true)
    #expect(store.problem?.contains("Temporary journal failure.") == false)
}

@Test @MainActor func historyKeepsCleanupWarningWithoutMisreportingAConfirmedWrite() async throws {
    let f = try IntegrityFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.root)
    let store = ShotHistoryStore(directory: f.root, journal: journal, enabled: false, testHook: { stage in
        if stage == .willCleanCandidate { throw POSIXError(.EACCES) }
    })
    f.histories.append(store)
    let session = UUID()
    let route = RecordingRoute(destination: .card, camera: session, recorder: session, format: "", since: nil)
    let record = TakeCoordinator(route: route, owner: .manual, shotID: UUID(), title: "A").record
    store.record(record, persist: true)
    await store.waitForWrites()
    #expect(!store.recordsIncomplete && store.problem == TakeJournal.cleanupWarning)
    #expect(store.attempts.first?.id == record.id)
    let snapshot = store.snapshot()
    store.restore(snapshot)
    store.record(record, persist: true)
    await store.waitForWrites()
    #expect(!store.recordsIncomplete && store.problem == TakeJournal.cleanupWarning)
    let reopened = ShotHistoryStore(directory: f.root, journal: TakeJournal(directory: f.root), enabled: true)
    #expect(reopened.problem == TakeJournal.cleanupWarning && reopened.attempts.first?.id == record.id)
}

@Test @MainActor func directorSurfacesTakeLogCleanupWarning() async throws {
    let f = try IntegrityFixture()
    defer { f.clean() }
    let d = f.director(journalTestHook: { stage in
        if stage == .willCleanCandidate { throw POSIXError(.EACCES) }
    }), session = d.camera.sessionID
    let route = RecordingRoute(destination: .card, camera: session, recorder: session, format: "", since: nil)
    let first = TakeCoordinator(route: route, owner: .manual, shotID: nil, title: "First").record
    d.recordAttempt(first)
    let second = TakeCoordinator(route: route, owner: .manual, shotID: nil, title: "Second").record
    d.recordAttempt(second)
    await d.historyStore.waitForWrites()
    #expect(d.historyProblem == TakeJournal.cleanupWarning && !d.historyStore.recordsIncomplete)
    #expect(d.notes.contains { $0.kind == .problem && $0.text == TakeJournal.cleanupWarning })
    #expect(f.requests.commands.isEmpty)
}

@Test @MainActor func scriptArchiveRejectsSymlinkFIFOAndOversizeWithoutChangingThem() throws {
    for kind in ["link", "fifo", "large"] {
        let f = try IntegrityFixture()
        defer { f.clean() }
        let target = f.root.appendingPathComponent("original")
        let original = Data("do not touch".utf8)
        try original.write(to: target)
        switch kind {
        case "link":
            try FileManager.default.createSymbolicLink(at: f.script, withDestinationURL: target)
        case "fifo":
            let status = f.script.path.withCString { Darwin.mkfifo($0, mode_t(0o600)) }
            try #require(status == 0)
        default:
            try #require(FileManager.default.createFile(atPath: f.script.path, contents: Data()))
            let handle = try FileHandle(forWritingTo: f.script)
            try handle.truncate(atOffset: UInt64(Director.maximumScriptBytes) + 1)
            try handle.close()
        }
        let d = f.director()
        #expect(d.scriptUnreadable && d.script == nil)
        d.save()
        #expect(throws: ShotPlanError.self) {
            _ = try d.addShot(ShotFields(title: "Blocked", line: "", framing: "", light: "", seconds: 3),
                              expecting: d.scriptRevision)
        }
        #expect(try Data(contentsOf: target) == original)
        if kind == "link" {
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: f.script.path) == target.path)
        } else if kind == "fifo" {
            var info = stat()
            #expect(f.script.path.withCString { lstat($0, &info) } == 0)
            #expect((info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFIFO))
        } else {
            let attrs = try FileManager.default.attributesOfItem(atPath: f.script.path)
            #expect((attrs[.size] as? NSNumber)?.uint64Value == UInt64(Director.maximumScriptBytes) + 1)
        }
    }
}
