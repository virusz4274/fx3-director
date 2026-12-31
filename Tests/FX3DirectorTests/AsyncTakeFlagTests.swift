import Darwin
import Foundation
import StudioCore
import Testing
@testable import FX3Director

private struct FlagFixtureArchive: Codable {
    let version: Int
    let flagged: [UUID]
}

/// Hold or fail only the archive worker. A regression that calls the hook on
/// the main thread fails instead of parking the UI on a semaphore.
private final class FlagWriteProbe: @unchecked Sendable {
    private enum ProbeError: Error { case calledOnMainThread }
    private let lock = NSLock()
    private let holds: [Int: DispatchSemaphore]
    private let failOpen: Set<Int>
    private let failAfterInstall: Set<Int>
    private let failAfterCoordination: Set<Int>
    private var released = Set<Int>()
    private var openings = 0
    private var installations = 0
    private var mainThreadHook = false

    init(hold: Set<Int> = [], failOpen: Set<Int> = [], failAfterInstall: Set<Int> = [],
         failAfterCoordination: Set<Int> = []) {
        holds = Dictionary(uniqueKeysWithValues: hold.map { ($0, DispatchSemaphore(value: 0)) })
        self.failOpen = failOpen
        self.failAfterInstall = failAfterInstall
        self.failAfterCoordination = failAfterCoordination
    }

    var openedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return openings
    }

    var installedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return installations
    }

    var ranOnMainThread: Bool {
        lock.lock(); defer { lock.unlock() }
        return mainThreadHook
    }

    func check(_ stage: StudioStorage.ArchiveFile.WriteStage) throws {
        let onMain = Thread.isMainThread
        var gate: DispatchSemaphore?
        var fail = false
        lock.lock()
        mainThreadHook = mainThreadHook || onMain
        switch stage {
        case .openedCandidate:
            openings += 1
            gate = holds[openings]
            fail = failOpen.contains(openings)
        case .didInstall:
            installations += 1
            fail = failAfterInstall.contains(openings)
        case .didCoordinate:
            fail = failAfterCoordination.contains(openings)
        default:
            break
        }
        lock.unlock()
        if onMain { throw ProbeError.calledOnMainThread }
        gate?.wait()
        if fail { throw POSIXError(.EIO) }
    }

    func release(_ attempt: Int) {
        lock.lock()
        let gate = released.insert(attempt).inserted ? holds[attempt] : nil
        lock.unlock()
        gate?.signal()
    }

    func releaseAll() {
        for attempt in holds.keys { release(attempt) }
    }
}

/// Move only this fixture's candidate to model failed pre-install cleanup.
private final class FlagCleanupProbe: @unchecked Sendable {
    private let root: URL
    private let lock = NSLock()
    private var moved: URL?

    init(root: URL) { self.root = root }

    var retained: URL? {
        lock.lock(); defer { lock.unlock() }
        return moved
    }

    func check(_ stage: StudioStorage.ArchiveFile.WriteStage) throws {
        guard stage == .willInstall else { return }
        lock.lock()
        let alreadyMoved = moved != nil
        lock.unlock()
        guard !alreadyMoved else { return }
        let candidates = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(".") && $0.pathExtension == "tmp" }
        guard candidates.count == 1, let source = candidates.first,
              source.deletingLastPathComponent() == root,
              source.resolvingSymlinksInPath() == source else {
            throw CameraError("Unexpected fixture candidate")
        }
        var info = stat()
        guard lstat(source.path, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            throw CameraError("Fixture candidate is not a regular file")
        }
        let destination = root.appendingPathComponent("retained-\(UUID()).json")
        guard destination.deletingLastPathComponent() == root,
              lstat(destination.path, &info) != 0, errno == ENOENT else {
            throw CameraError("Fixture recovery target already exists")
        }
        guard Darwin.rename(source.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        lock.lock(); moved = destination; lock.unlock()
        throw POSIXError(.EIO)
    }
}

/// This model is entirely in memory and has no USB, network or device access.
@MainActor private final class FlagFixtureRecorder: TetherCamera, CameraMovie {
    var movie: (any CameraMovie)? { self }
    private(set) var rolling = false
    private(set) var starts = 0
    private(set) var stops = 0

    func open() async throws {}
    func close() async throws {}
    func readings() async throws -> [CameraReadout] { [] }
    func available() async throws -> Bool { true }
    func elapsed() async throws -> Int { rolling ? 1 : 0 }
    func start() async throws -> Int { starts += 1; rolling = true; return 1 }
    func stop() async throws { stops += 1; rolling = false }
}

@MainActor private func waitForFlagFixture(_ condition: @MainActor () -> Bool) async throws {
    for _ in 0..<500 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw CameraError("Timed out waiting for the isolated flag fixture.")
}

private func flagFixtureRecord(title: String = "Synthetic take") -> TakeRecord {
    let session = UUID()
    let route = RecordingRoute(destination: .card, camera: session, recorder: session, format: "", since: nil)
    var take = TakeCoordinator(route: route, owner: .manual, shotID: nil, title: title)
    take.uncertain()
    return take.record
}

private func flagFixtureData(_ ids: [UUID], version: Int = 1) throws -> Data {
    try JSONEncoder().encode(FlagFixtureArchive(version: version, flagged: ids))
}

@MainActor private final class AsyncFlagFixture {
    let root: URL
    let suite: String
    let defaults: UserDefaults
    let probe: FlagWriteProbe
    let recorder: FlagFixtureRecorder
    let camera: Camera
    let director: Director
    private var standaloneHistories: [ShotHistoryStore] = []

    var flagsFile: URL { root.appendingPathComponent("take-flags.v1.json") }

    init(probe: FlagWriteProbe = FlagWriteProbe(), initialFlags: Data? = nil) throws {
        let root = TestScratch.parent.appendingPathComponent("AsyncTakeFlag-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        if let initialFlags {
            try initialFlags.write(to: root.appendingPathComponent("take-flags.v1.json"), options: .withoutOverwriting)
        }
        let suite = "AsyncTakeFlagTests.\(UUID())"
        guard let defaults = UserDefaults(suiteName: suite) else {
            try? FileManager.default.removeItem(at: root)
            throw CameraError("Could not create isolated fixture preferences.")
        }
        let frames = FrameStore()
        let phones = BlackmagicPhones(defaults: defaults, makeChannel: { nil })
        let camera = Camera(frames: frames, phones: phones)
        camera.wantsLiveView = false
        let obs = OBS { _, _ in throw CameraError("Unexpected OBS request in flag fixture") }
        let director = Director(camera: camera, frames: frames, obs: obs, defaults: defaults, directory: root,
                                flagTestHook: probe.check)
        director.speak = false
        self.root = root
        self.suite = suite
        self.defaults = defaults
        self.probe = probe
        self.recorder = FlagFixtureRecorder()
        self.camera = camera
        self.director = director
    }

    func addLiveRecord(_ record: TakeRecord) {
        director.captureAttemptOrigin(record)
        director.historyStore.record(record, persist: false)
        director.publishShotHistory()
    }

    func makeStandaloneHistory() -> ShotHistoryStore {
        let history = ShotHistoryStore(directory: root, journal: TakeJournal(directory: root), enabled: true,
                                       flagTestHook: probe.check)
        standaloneHistories.append(history)
        return history
    }

    func connectSyntheticRecorder() async throws {
        let recorder = recorder
        let model = TetherModel(name: "In-memory flag test recorder", setup: "", make: { recorder })
        let source = CameraSource(id: "fixture.async-flag", name: model.name, model: model)
        await camera.select(source, connect: false)
        camera.wantsLiveView = false
        camera.tether.connect(model, demo: false, preview: false)
        try await waitForFlagFixture { self.camera.isReady && self.camera.canRecord }
    }

    func savedArchive() throws -> FlagFixtureArchive {
        try JSONDecoder().decode(FlagFixtureArchive.self, from: Data(contentsOf: flagsFile))
    }

    func flagFileInfo() throws -> stat {
        var info = stat()
        guard flagsFile.path.withCString({ Darwin.lstat($0, &info) }) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return info
    }

    /// Replace only this fixture's file with a distinct, byte-identical inode.
    func replaceWithIdenticalArchive() throws {
        let replacement = root.appendingPathComponent("external-\(UUID()).json")
        try FileManager.default.copyItem(at: flagsFile, to: replacement)
        let status = replacement.path.withCString { source in
            flagsFile.path.withCString { destination in Darwin.rename(source, destination) }
        }
        guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    func cleanup() {
        // A failing assertion or thrown error must never leave a held worker.
        probe.releaseAll()
        director.stopEverything()
        director.observationMonitor?.cancel()
        director.takeMonitor?.cancel()
        camera.shutdown()
        defaults.removePersistentDomain(forName: suite)
        // Never remove even fixture-owned files while either worker or a
        // recorder job could still read or write them.
        guard director.historyStore.isIdleForTests, standaloneHistories.allSatisfy(\.isIdleForTests),
              camera.tether.phase == .idle, director.busy == nil, !director.recorderBusy,
              director.manualTake == nil, director.runningTake == nil else { return }
        try? FileManager.default.removeItem(at: root)
    }
}

@Test @MainActor func heldFlagSavePublishesOnlyAfterVerificationAndDoesNotBlockSyntheticStop() async throws {
    let probe = FlagWriteProbe(hold: [1])
    let f = try AsyncFlagFixture(probe: probe)
    defer { f.cleanup() }
    try await f.connectSyntheticRecorder()
    let d = f.director
    let record = flagFixtureRecord()
    let other = flagFixtureRecord(title: "Another synthetic take")
    f.addLiveRecord(record)
    f.addLiveRecord(other)
    let initialRevision = d.historyStore.writeRevision
    let context = ShotChecklistActions.Context(director: d)
    try ShotChecklistActions.setFlag(true, takeID: record.id, director: d, expecting: context)
    try await waitForFlagFixture { probe.openedCount == 1 }

    #expect(d.historyStore.flagWritePending && !d.historyStore.canSaveFlags && !d.canFlagTakes)
    #expect(d.historyStore.unsavedStatus == .saving && d.historyStore.writeRevision != initialRevision)
    #expect(d.historyStore.unsavedActivityMessage == ShotHistoryStore.pendingFlagMessage)
    #expect(d.historyProblem?.contains(ShotHistoryStore.pendingFlagMessage) == true)
    #expect(d.shotHistory.first { $0.id == record.id }?.flagged == false)
    #expect(!FileManager.default.fileExists(atPath: f.flagsFile.path))
    let revision = d.historyStore.writeRevision
    // Even a request matching the old, visible value is not a safe no-op.
    #expect(throws: CameraError.self) { try d.setTakeFlag(false, takeID: record.id) }
    #expect(throws: CameraError.self) { try d.setTakeFlag(true, takeID: record.id) }
    #expect(throws: CameraError.self) { try d.setTakeFlag(true, takeID: other.id) }
    #expect(d.historyStore.writeRevision == revision)

    let lifecycle = TetherLifecycle()
    lifecycle.director = d
    let risk = try #require(lifecycle.takeHistoryQuitRisk())
    #expect(risk.status == .saving && risk.revision == revision)
    #expect(risk.status.activityMessage.contains("flag") && risk.status.quitExplanation.contains("flag"))
    let deniedQuit = lifecycle.mayQuitWithUnsavedTakeHistory { _ in false }
    let approvedQuit = lifecycle.mayQuitWithUnsavedTakeHistory { _ in true }
    #expect(!deniedQuit && approvedQuit)

    d.toggleRecord()
    try await waitForFlagFixture { f.recorder.starts == 1 && d.manualTake != nil && d.busy == nil }
    let takeID = try #require(d.manualTake?.record.id)
    d.toggleRecord()
    try await waitForFlagFixture { f.recorder.stops == 1 && d.manualTake == nil && !d.recorderBusy }
    await d.historyStore.waitForJournalWrites()
    #expect(!f.recorder.rolling && d.historyStore.flagWritePending)
    #expect(d.historyStore.attempts.first { $0.id == takeID }?.outcome == .stopped)
    #expect(d.shotHistory.first { $0.id == record.id }?.flagged == false)

    probe.release(1)
    await d.historyStore.waitForFlagWrites()
    #expect(!probe.ranOnMainThread && d.historyStore.unsavedStatus == nil)
    #expect(d.historyStore.canSaveFlags && d.shotHistory.first { $0.id == record.id }?.flagged == true)
    let saved = try f.savedArchive()
    #expect(saved.version == 1 && Set(saved.flagged) == Set([record.id]))
    #expect(lifecycle.takeHistoryQuitRisk() == nil)
    await f.camera.finish()
}

@Test @MainActor func standaloneFlagStoreRetainsUnknownIDsAndPublishesItsOwnAcknowledgement() async throws {
    let orphan = UUID()
    let f = try AsyncFlagFixture(initialFlags: flagFixtureData([orphan]))
    defer { f.cleanup() }
    let store = f.makeStandaloneHistory() // No Director callback is installed.
    let record = flagFixtureRecord()
    store.record(record, persist: false)
    try store.setFlag(true, takeID: record.id, persist: true)
    await store.waitForFlagWrites()
    let saved = try f.savedArchive()
    let sorted = saved.flagged.sorted { $0.uuidString < $1.uuidString }
    #expect(saved.version == 1 && saved.flagged == sorted)
    #expect(Set(saved.flagged) == Set([orphan, record.id]))
    #expect(store.attempts.first?.flagged == true && store.unsavedStatus == nil)

    try store.setFlag(false, takeID: record.id, persist: true)
    await store.waitForFlagWrites()
    let afterClear = try f.savedArchive()
    #expect(Set(afterClear.flagged) == Set([orphan]))
    #expect(store.attempts.first?.flagged == false && store.canSaveFlags)
    #expect(!f.probe.ranOnMainThread)
}

@Test @MainActor func ordinaryFlagFailureCanBeRetriedOrExplicitlyDiscarded() async throws {
    let probe = FlagWriteProbe(failOpen: [1, 3])
    let f = try AsyncFlagFixture(probe: probe)
    defer { f.cleanup() }
    let d = f.director
    let record = flagFixtureRecord()
    f.addLiveRecord(record)
    try d.setTakeFlag(true, takeID: record.id)
    await d.historyStore.waitForFlagWrites()
    let first = try #require(d.failedFlagChangeID)
    let description = try #require(d.failedFlagChangeDescription)
    #expect(description.contains(record.title) && description.contains(record.id.uuidString))
    #expect(d.hasRecoverableFlagFailure && d.canResolveFlagFailure && !d.canFlagTakes)
    #expect(d.historyStore.unsavedStatus == .needsAttention)
    #expect(d.historyStore.unsavedActivityMessage?.contains("take-flag") == true)
    #expect(d.historyProblem?.contains("Could not save the flag change") == true)
    #expect(d.shotHistory.first?.flagged == false && !FileManager.default.fileExists(atPath: f.flagsFile.path))
    #expect(!d.retryFailedFlagWrite(expecting: UUID()))
    #expect(!d.discardFailedFlagWrite(expecting: UUID()))

    let beforeRetry = d.historyStore.writeRevision
    #expect(d.retryFailedFlagWrite(expecting: first))
    #expect(d.historyStore.writeRevision != beforeRetry && d.historyStore.unsavedStatus == .saving)
    await d.historyStore.waitForFlagWrites()
    #expect(d.shotHistory.first?.flagged == true && d.historyStore.unsavedStatus == nil)
    let retriedArchive = try f.savedArchive()
    #expect(d.failedFlagChangeID == nil && Set(retriedArchive.flagged) == Set([record.id]))
    let savedBytes = try Data(contentsOf: f.flagsFile)

    // The third write fails before installation; discarding its intent must
    // leave the previously confirmed flags and file untouched.
    try d.setTakeFlag(false, takeID: record.id)
    await d.historyStore.waitForFlagWrites()
    let second = try #require(d.failedFlagChangeID)
    #expect(second != first && d.shotHistory.first?.flagged == true)
    #expect(!d.retryFailedFlagWrite(expecting: first) && !d.discardFailedFlagWrite(expecting: first))
    let beforeDiscard = d.historyStore.writeRevision
    // Discarding a known pre-install failure is allowed even while edits are locked.
    d.countdown = 1
    #expect(!d.canResolveFlagFailure && d.canDiscardFlagFailure)
    #expect(!d.retryFailedFlagWrite(expecting: second))
    #expect(d.discardFailedFlagWrite(expecting: second))
    d.countdown = nil
    #expect(d.historyStore.writeRevision != beforeDiscard && d.historyStore.unsavedStatus == nil)
    let bytesAfterDiscard = try Data(contentsOf: f.flagsFile)
    #expect(d.canFlagTakes && bytesAfterDiscard == savedBytes)
    try d.setTakeFlag(false, takeID: record.id)
    await d.historyStore.waitForFlagWrites()
    let clearedArchive = try f.savedArchive()
    #expect(d.shotHistory.first?.flagged == false && clearedArchive.flagged.isEmpty)
    #expect(probe.openedCount == 4 && !probe.ranOnMainThread)
}

@Test @MainActor func flagCleanupWarningSurvivesAConfirmedRetry() async throws {
    let root = TestScratch.parent.appendingPathComponent("FlagCleanup-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    let probe = FlagCleanupProbe(root: root)
    let store = ShotHistoryStore(directory: root, journal: TakeJournal(directory: root), enabled: true,
                                 flagTestHook: probe.check)
    defer { if store.isIdleForTests { try? FileManager.default.removeItem(at: root) } }
    let record = flagFixtureRecord()
    store.record(record, persist: false)
    try store.setFlag(true, takeID: record.id, persist: true)
    await store.waitForFlagWrites()
    let intent = try #require(store.failedFlagChangeID)
    let retained = try #require(probe.retained)
    let savedCandidate = try JSONDecoder().decode(FlagFixtureArchive.self, from: Data(contentsOf: retained))
    #expect(Set(savedCandidate.flagged) == Set([record.id]))
    #expect(store.problem?.contains("temporary file") == true && store.attempts.first?.flagged == false)
    #expect(store.canResolveFlagFailure && store.retryFailedFlagWrite(expecting: intent))
    await store.waitForFlagWrites()
    let archive = root.appendingPathComponent("take-flags.v1.json")
    let confirmed = try JSONDecoder().decode(FlagFixtureArchive.self, from: Data(contentsOf: archive))
    #expect(Set(confirmed.flagged) == Set([record.id]) && store.attempts.first?.flagged == true)
    #expect(store.problem?.contains("temporary file") == true && store.unsavedStatus == nil)
    #expect(FileManager.default.fileExists(atPath: retained.path))

    // If a verified update cannot be attached to a live demo snapshot, the
    // fail-closed fallback must warn and refuse any subsequent flag write.
    store.flagPublicationFailed()
    #expect(store.unsavedStatus == .needsAttention && !store.canSaveFlags)
    #expect(store.problem?.contains("live display could not be updated safely") == true)
    #expect(throws: CameraError.self) { try store.setFlag(false, takeID: record.id, persist: true) }
}

@Test @MainActor func staleFlagWriterCannotOverwriteOrRetryAConflictingArchive() async throws {
    let f = try AsyncFlagFixture()
    defer { f.cleanup() }
    let stale = f.makeStandaloneHistory() // Both writers loaded the same absent archive.
    let record = flagFixtureRecord()
    f.addLiveRecord(record)
    stale.record(record, persist: false)

    try f.director.setTakeFlag(true, takeID: record.id)
    await f.director.historyStore.waitForFlagWrites()
    let winner = try Data(contentsOf: f.flagsFile)
    try stale.setFlag(true, takeID: record.id, persist: true)
    await stale.waitForFlagWrites()
    let intent = try #require(stale.failedFlagChangeID)
    #expect(stale.problem?.contains("changed outside this window") == true)
    #expect(stale.attempts.first?.flagged == false && !stale.canSaveFlags)
    #expect(stale.unsavedStatus == .needsAttention && !stale.recordsIncomplete)
    #expect(!stale.retryFailedFlagWrite(expecting: intent) && !stale.discardFailedFlagWrite(expecting: intent))
    #expect(throws: CameraError.self) { try stale.setFlag(false, takeID: record.id, persist: true) }
    #expect(throws: CameraError.self) { try stale.setFlag(true, takeID: record.id, persist: true) }
    #expect(try Data(contentsOf: f.flagsFile) == winner)
    #expect(f.probe.openedCount == 1) // The conflict occurred before a second candidate.
}

@Test @MainActor func identicalByteReplacementDuringFlagSaveIsAConflict() async throws {
    let orphan = UUID()
    let baseline = try flagFixtureData([orphan])
    let probe = FlagWriteProbe(hold: [1])
    let f = try AsyncFlagFixture(probe: probe, initialFlags: baseline)
    defer { f.cleanup() }
    let record = flagFixtureRecord()
    f.addLiveRecord(record)
    try f.director.setTakeFlag(true, takeID: record.id)
    try await waitForFlagFixture { probe.openedCount == 1 }
    let before = try f.flagFileInfo()
    try f.replaceWithIdenticalArchive()
    let after = try f.flagFileInfo()
    #expect(before.st_dev != after.st_dev || before.st_ino != after.st_ino)
    #expect(try Data(contentsOf: f.flagsFile) == baseline)

    probe.release(1)
    await f.director.historyStore.waitForFlagWrites()
    let intent = try #require(f.director.failedFlagChangeID)
    #expect(f.director.historyProblem?.contains("changed outside this window") == true)
    #expect(f.director.shotHistory.first?.flagged == false && !f.director.canFlagTakes)
    #expect(!f.director.retryFailedFlagWrite(expecting: intent))
    #expect(!f.director.discardFailedFlagWrite(expecting: intent))
    #expect(throws: CameraError.self) { try f.director.setTakeFlag(false, takeID: record.id) }
    let afterConflict = try Data(contentsOf: f.flagsFile)
    #expect(afterConflict == baseline && probe.openedCount == 1)
}

@Test(arguments: [false, true])
@MainActor func unverifiedFlagInstallStaysQuarantinedAcrossDemo(afterCoordination: Bool) async throws {
    let probe = FlagWriteProbe(failAfterInstall: afterCoordination ? [] : [1],
                               failAfterCoordination: afterCoordination ? [1] : [])
    let f = try AsyncFlagFixture(probe: probe)
    defer { f.cleanup() }
    let d = f.director
    let record = flagFixtureRecord()
    f.addLiveRecord(record)
    try d.setTakeFlag(true, takeID: record.id)
    await d.historyStore.waitForFlagWrites()
    let intent = try #require(d.failedFlagChangeID)
    let installed = try Data(contentsOf: f.flagsFile)
    let installedArchive = try f.savedArchive()
    #expect(Set(installedArchive.flagged) == Set([record.id]))
    #expect(d.shotHistory.first?.flagged == false && d.historyStore.unsavedStatus == .needsAttention)
    #expect(d.historyProblem?.contains("may have changed while saving") == true)
    #expect(!d.historyStore.canSaveFlags && !d.hasRecoverableFlagFailure)
    #expect(!d.retryFailedFlagWrite(expecting: intent) && !d.discardFailedFlagWrite(expecting: intent))
    #expect(throws: CameraError.self) { try d.setTakeFlag(false, takeID: record.id) }
    #expect(throws: CameraError.self) { try d.setTakeFlag(true, takeID: record.id) }

    f.camera.startDemo()
    try #require(f.camera.demo && d.canFlagTakes)
    try d.setTakeFlag(true, takeID: record.id) // Temporary even while the live archive is quarantined.
    #expect(d.shotHistory.first?.flagged == true)
    f.camera.disconnect()
    #expect(d.restoreDemoIfNeeded())
    #expect(d.shotHistory.first?.flagged == false && !d.canFlagTakes)
    #expect(d.historyProblem?.contains("may have changed while saving") == true)
    #expect(try Data(contentsOf: f.flagsFile) == installed)
    #expect(probe.openedCount == 1 && probe.installedCount == 1 && !probe.ranOnMainThread)
}

@Test(arguments: [false, true])
@MainActor func liveFlagAcknowledgementKeepsDemoAndLiveSnapshotsSeparate(finishDuringDemo: Bool) async throws {
    let live = flagFixtureRecord(title: "Live")
    let orphan = UUID()
    let baseline = try flagFixtureData([live.id, orphan])
    let probe = FlagWriteProbe(hold: [1])
    let f = try AsyncFlagFixture(probe: probe, initialFlags: baseline)
    defer { f.cleanup() }
    let d = f.director
    f.addLiveRecord(live)
    try d.setTakeFlag(false, takeID: live.id)
    try await waitForFlagFixture { probe.openedCount == 1 }
    f.camera.startDemo()
    try #require(f.camera.demo && d.canFlagTakes)
    let demo = flagFixtureRecord(title: "Temporary demo")
    d.recordAttempt(demo)
    try d.setTakeFlag(true, takeID: demo.id)

    // A delayed live record update and its journal acknowledgement must not
    // replace either the pending flag snapshot or temporary demo flags.
    var laterLive = live
    laterLive.review = "Live review received during demo"
    d.recordAttempt(laterLive)
    await d.historyStore.waitForJournalWrites()
    #expect(d.shotHistory.first { $0.id == live.id }?.flagged == true)
    #expect(d.shotHistory.first { $0.id == demo.id }?.flagged == true)
    #expect(try Data(contentsOf: f.flagsFile) == baseline)

    if finishDuringDemo {
        probe.release(1)
        await d.historyStore.waitForFlagWrites()
        #expect(d.shotHistory.first { $0.id == live.id }?.flagged == true)
        #expect(d.shotHistory.first { $0.id == demo.id }?.flagged == true)
        #expect(d.historyStore.unsavedStatus == nil)
    }
    f.camera.disconnect()
    #expect(!f.camera.demo)
    #expect(d.restoreDemoIfNeeded())
    #expect(!d.shotHistory.contains { $0.id == demo.id })
    #expect(d.shotHistory.first { $0.id == live.id }?.flagged == !finishDuringDemo)
    if !finishDuringDemo {
        #expect(d.historyStore.unsavedStatus == .saving)
        probe.release(1)
        await d.historyStore.waitForFlagWrites()
    }
    #expect(d.shotHistory.first { $0.id == live.id }?.flagged == false)
    #expect(d.shotHistory.first { $0.id == live.id }?.record.review == laterLive.review)
    let restoredArchive = try f.savedArchive()
    #expect(Set(restoredArchive.flagged) == Set([orphan]))
    #expect(d.historyStore.unsavedStatus == nil && !d.historyStore.recordsIncomplete)
    let demoFile = d.journalDirectory.appendingPathComponent(demo.id.uuidString + ".json")
    #expect(!FileManager.default.fileExists(atPath: demoFile.path) && !probe.ranOnMainThread)
}

@Test @MainActor func flagFailureDuringDemoRetainsLiveIntentButNeverRetriesDemoFlags() async throws {
    let probe = FlagWriteProbe(hold: [1], failOpen: [1])
    let f = try AsyncFlagFixture(probe: probe)
    defer { f.cleanup() }
    let d = f.director
    let live = flagFixtureRecord(title: "Live")
    f.addLiveRecord(live)
    try d.setTakeFlag(true, takeID: live.id)
    try await waitForFlagFixture { probe.openedCount == 1 }
    f.camera.startDemo()
    try #require(f.camera.demo)
    try d.setTakeFlag(true, takeID: live.id)
    let demo = flagFixtureRecord(title: "Demo only")
    d.recordAttempt(demo)
    try d.setTakeFlag(true, takeID: demo.id)

    probe.release(1)
    await d.historyStore.waitForFlagWrites()
    let intent = try #require(d.failedFlagChangeID)
    #expect(d.hasRecoverableFlagFailure && !d.canResolveFlagFailure)
    #expect(d.historyStore.unsavedStatus == .needsAttention)
    #expect(!d.retryFailedFlagWrite(expecting: intent) && !d.discardFailedFlagWrite(expecting: intent))
    #expect(d.shotHistory.first { $0.id == live.id }?.flagged == true)
    #expect(d.shotHistory.first { $0.id == demo.id }?.flagged == true)
    #expect(!FileManager.default.fileExists(atPath: f.flagsFile.path) && probe.openedCount == 1)

    f.camera.disconnect()
    #expect(d.restoreDemoIfNeeded() && d.canResolveFlagFailure)
    #expect(d.shotHistory.first { $0.id == live.id }?.flagged == false)
    #expect(!d.shotHistory.contains { $0.id == demo.id })
    #expect(d.retryFailedFlagWrite(expecting: intent))
    await d.historyStore.waitForFlagWrites()
    #expect(d.shotHistory.first { $0.id == live.id }?.flagged == true)
    let retriedArchive = try f.savedArchive()
    #expect(Set(retriedArchive.flagged) == Set([live.id]))
    #expect(d.historyStore.unsavedStatus == nil && probe.openedCount == 2 && !probe.ranOnMainThread)
}

@Test @MainActor func quitRechecksWhenFlagFailsWhileJournalAlreadyNeedsAttention() async throws {
    let probe = FlagWriteProbe(hold: [1], failOpen: [1])
    let f = try AsyncFlagFixture(probe: probe)
    defer { f.cleanup() }
    let d = f.director
    let record = flagFixtureRecord()
    f.addLiveRecord(record)
    d.historyStore.record(record, persist: true, writer: { _ in throw CameraError("Synthetic journal failure") })
    d.publishShotHistory()
    #expect(d.historyStore.unsavedStatus == .needsAttention)
    try d.setTakeFlag(true, takeID: record.id)
    try await waitForFlagFixture { probe.openedCount == 1 }
    let lifecycle = TetherLifecycle()
    lifecycle.director = d
    let first = try #require(lifecycle.takeHistoryQuitRisk())
    #expect(first.status == .needsAttention && first.status.quitExplanation.contains("flag"))
    let approved = lifecycle.confirmCurrentUnsavedRisks(confirmTakeHistory: { _ in true })
    #expect(approved.allowed && approved.approved.takeHistory == first)

    probe.release(1)
    await d.historyStore.waitForFlagWrites()
    let failed = try #require(lifecycle.takeHistoryQuitRisk())
    #expect(failed.status == first.status && failed.revision != first.revision)
    var confirmations: [ShotHistoryStore.UnsavedStatus] = []
    let rejected = lifecycle.confirmCurrentUnsavedRisks(startingWith: approved.approved,
        confirmTakeHistory: { status in confirmations.append(status); return false })
    #expect(!rejected.allowed && confirmations == [.needsAttention])
    let intent = try #require(d.failedFlagChangeID)
    #expect(d.discardFailedFlagWrite(expecting: intent))
    #expect(d.historyStore.unsavedStatus == .needsAttention) // The journal failure still exists.
}
