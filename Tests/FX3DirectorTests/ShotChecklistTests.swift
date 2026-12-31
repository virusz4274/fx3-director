import Foundation
import StudioCore
import Testing
@testable import FX3Director

/// No discovery, real equipment, standard preferences or production archives.
@MainActor private final class ChecklistFixture {
    let suite = "ShotChecklistTests.\(UUID())"
    let directory = TestScratch.parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
    var defaults: UserDefaults { UserDefaults(suiteName: suite)! }
    var scriptFile: URL { directory.appendingPathComponent("script.json") }
    var flagsFile: URL { directory.appendingPathComponent("take-flags.v1.json") }
    var takes: URL { directory.appendingPathComponent("Takes", isDirectory: true) }
    var histories: [ShotHistoryStore] = []

    init() throws { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }

    func director(offline: Bool = false, obs: OBS? = nil) -> Director {
        let frames = FrameStore()
        let camera = Camera(frames: frames, simulatedOnly: offline)
        camera.wantsLiveView = false
        let director = Director(camera: camera, frames: frames, obs: obs, defaults: defaults, directory: directory)
        director.speak = false
        histories.append(director.historyStore)
        return director
    }

    func clean() {
        defaults.removePersistentDomain(forName: suite)
        guard histories.allSatisfy(\.isIdleForTests) else { return }
        try? FileManager.default.removeItem(at: directory)
    }
}

private func checklistFields(_ title: String) -> ShotFields {
    ShotFields(title: title, line: "Hello there", framing: "Close", light: "Soft", seconds: 5)
}

/// Actual pre-link journal shape: no `created` or `parentTakeID` keys. Dates
/// are encoded as JSONEncoder's default seconds since the reference date.
private func oldChecklistJournal(id: UUID, shotID: UUID, owner: String, destination: String = "obs",
                                 outcome: String, started: Double? = nil, ended: Double? = nil) throws -> Data {
    var fields: [String: Any] = ["id": id.uuidString, "shotID": shotID.uuidString, "title": "Old take",
                                 "owner": owner, "destination": destination, "outcome": outcome]
    if let started { fields["started"] = started }
    if let ended { fields["ended"] = ended }
    return try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
}

/// Synthesize coordinator observations only; no camera or OBS commands occur.
private func checklistTake(shotID: UUID, outcome: TakeRecord.Outcome, path: String? = nil) throws -> TakeCoordinator {
    let session = UUID(), start = Date(timeIntervalSince1970: 100)
    func route(_ since: Date?) -> RecordingRoute {
        .init(destination: .card, camera: session, recorder: session, format: "", since: since)
    }
    var take = TakeCoordinator(route: route(nil), owner: .manual, shotID: shotID, title: "Test")
    _ = try take.arm(current: route(nil), cancelled: false)
    if outcome == .starting { return take }
    if outcome == .unknown { take.uncertain(); return take }
    try take.confirm(route(start), at: start, offset: nil)
    if outcome == .recording { return take }
    if outcome == .interrupted {
        do { _ = try take.requestStop(route(nil), at: start.addingTimeInterval(3)) }
        catch TakeCoordinator.Failure.interrupted {}
        return take
    }
    let cancelled = outcome == .cancelled
    _ = try take.requestStop(route(start), at: start.addingTimeInterval(3), explicit: true, cancelled: cancelled)
    try take.confirmStop(route(nil), at: start.addingTimeInterval(3), path: path, cancelled: cancelled)
    return take
}

@Test @MainActor func checklistPreservesLegacyAggregatesFailuresFlagsAndMedia() async throws {
    let f = try ChecklistFixture()
    defer { f.clean() }
    let d = f.director()
    var shot = Shot(title: "Opening", line: "Hello", framing: "", light: "", seconds: 5)
    shot.takes = 3 // Older aggregate; only one of its successful journals remains.
    d.script = Script(title: "Plan", look: "", shots: [shot])
    let media = f.directory.appendingPathComponent("original.mov")
    let mediaBytes = Data("preserved original".utf8)
    try mediaBytes.write(to: media)
    let stopped = try checklistTake(shotID: shot.id, outcome: .stopped, path: media.path)
    let unknown = try checklistTake(shotID: shot.id, outcome: .unknown)
    let cancelled = try checklistTake(shotID: shot.id, outcome: .cancelled)
    let interrupted = try checklistTake(shotID: shot.id, outcome: .interrupted)
    for take in [stopped, unknown, cancelled, interrupted] { d.recordAttempt(take.record) }
    #expect(d.attempts(for: shot.id).count == 4)
    #expect(d.legacyUnloggedTakeCount(for: shot.id) == 2)
    #expect(d.takeCount(for: shot.id) == 6)
    #expect(Set(d.attempts(for: shot.id).map(\.outcome)) == Set([.stopped, .unknown, .cancelled, .interrupted]))
    try d.setTakeFlag(true, takeID: unknown.record.id)
    await d.historyStore.waitForFlagWrites()
    let flagBytes = try Data(contentsOf: f.flagsFile)
    d.recordReview(Review(keep: true, note: "Looks good", fixes: ["Try a closer frame"]), for: stopped.record)
    await d.historyStore.waitForWrites()
    #expect(d.shot?.good == false && d.shotIndex == 0)
    #expect(try Data(contentsOf: f.flagsFile) == flagBytes)
    let peer = f.director()
    #expect(peer.takeCount(for: shot.id) == 6)
    #expect(peer.attempts(for: shot.id).first { $0.id == unknown.record.id }?.flagged == true)
    try peer.setTakeFlag(false, takeID: unknown.record.id)
    await peer.historyStore.waitForFlagWrites()
    let cleared = try Data(contentsOf: f.flagsFile)
    d.recordReview(Review(keep: true, note: "Late review", fixes: []), for: stopped.record)
    await d.historyStore.waitForWrites()
    #expect(try Data(contentsOf: f.flagsFile) == cleared)
    let reopened = f.director()
    #expect(reopened.attempts(for: shot.id).first { $0.id == unknown.record.id }?.flagged == false)
    #expect(reopened.attempts(for: shot.id).first { $0.id == stopped.record.id }?.record.review == "Late review")
    #expect(try Data(contentsOf: media) == mediaBytes)
}

@Test @MainActor func abandonedStartingAndRecordingJournalsAreUnknownWithoutRewriting() async throws {
    let f = try ChecklistFixture()
    defer { f.clean() }
    let d = f.director(), id = try d.addShot(checklistFields("Opening"), expecting: d.scriptRevision)
    var take = try checklistTake(shotID: id, outcome: .starting)
    d.recordAttempt(take.record)
    await d.historyStore.waitForWrites()
    let file = f.takes.appendingPathComponent(take.record.id.uuidString + ".json")
    var bytes = try Data(contentsOf: file)
    #expect(d.attempts(for: id).first?.outcome == .starting)
    var reopened = f.director()
    #expect(reopened.attempts(for: id).first?.outcome == .unknown)
    #expect(reopened.attempts(for: id).first?.record.outcome == .starting)
    #expect(try Data(contentsOf: file) == bytes)
    let start = Date(timeIntervalSince1970: 100)
    let route = RecordingRoute(destination: .card, camera: take.route.camera, recorder: take.route.recorder,
                               format: "", since: start)
    try take.confirm(route, at: start, offset: nil)
    d.recordAttempt(take.record)
    await d.historyStore.waitForWrites()
    bytes = try Data(contentsOf: file)
    #expect(d.attempts(for: id).first?.outcome == .recording)
    reopened = f.director()
    #expect(reopened.attempts(for: id).first?.outcome == .unknown)
    #expect(reopened.attempts(for: id).first?.record.outcome == .recording)
    #expect(try Data(contentsOf: file) == bytes)
}

@Test @MainActor func coordinatorUncertainJournalWarningSurvivesRetry() async throws {
    let f = try ChecklistFixture()
    defer { f.clean() }
    let journal = TakeJournal(directory: f.directory)
    let history = ShotHistoryStore(directory: f.directory, journal: journal, enabled: false, testHook: { stage in
        if stage == .didCoordinate { throw POSIXError(.EIO) }
    })
    f.histories.append(history)
    let take = try checklistTake(shotID: UUID(), outcome: .starting)
    history.record(take.record, persist: true)
    await history.waitForWrites()
    #expect(history.recordsIncomplete)
    #expect(history.problem?.contains(ShotHistoryStore.unverifiedUpdateMessage) == true)
    #expect(history.problem?.contains("take log may have changed") == true)
    let file = f.takes.appendingPathComponent(take.record.id.uuidString + ".json")
    let installed = try Data(contentsOf: file)
    let saved = try JSONDecoder().decode(TakeRecord.self, from: installed)
    #expect(saved == take.record)

    history.record(take.record, persist: true) // The journal rejects this retry.
    await history.waitForWrites()
    #expect(history.recordsIncomplete && history.problem?.contains("take log may have changed") == true)
    let afterRetry = try Data(contentsOf: file)
    #expect(afterRetry == installed)
    let other = try checklistTake(shotID: UUID(), outcome: .starting)
    history.record(other.record, persist: true)
    await history.waitForWrites()
    #expect(history.attempts.contains { $0.id == other.record.id })
    #expect(history.recordsIncomplete && history.problem?.contains("take log may have changed") == true)
}

@Test @MainActor func legacyOBSOverlapLeavesJournalsFlagsAndAggregateUnchanged() throws {
    let f = try ChecklistFixture()
    defer { f.clean() }
    var shot = Shot(title: "Old shot", line: "", framing: "", light: "", seconds: 5)
    shot.takes = 3 // Only some original journals survive.
    let script = try JSONEncoder().encode(Script(title: "Old plan", look: "", shots: [shot]))
    try script.write(to: f.scriptFile)
    try FileManager.default.createDirectory(at: f.takes, withIntermediateDirectories: true)
    let parentID = UUID(), sectionID = UUID()
    let parent = try oldChecklistJournal(id: parentID, shotID: shot.id, owner: "manual", outcome: "stopped",
                                         started: 100, ended: 200)
    let section = try oldChecklistJournal(id: sectionID, shotID: shot.id, owner: "timed", outcome: "marked",
                                          started: 120, ended: 130)
    let parentFile = f.takes.appendingPathComponent(parentID.uuidString + ".json")
    let sectionFile = f.takes.appendingPathComponent(sectionID.uuidString + ".json")
    try parent.write(to: parentFile)
    try section.write(to: sectionFile)
    let flags = Data("{\"version\":1,\"flagged\":[\"\(parentID.uuidString)\"]}".utf8)
    try flags.write(to: f.flagsFile)

    let d = f.director()
    #expect(d.historyProblem == nil && d.shot?.takes == 3)
    #expect(d.legacyOBSCountIsUncertain(for: shot.id))
    #expect(d.takeCount(for: shot.id) == 3 && d.legacyUnloggedTakeCount(for: shot.id) == 1)
    let attempts = d.attempts(for: shot.id)
    #expect(attempts.count == 2 && attempts.allSatisfy(\.countsAsAttempt))
    #expect(attempts.allSatisfy { $0.record.created == nil && $0.record.parentTakeID == nil })
    #expect(attempts.first { $0.id == parentID }?.flagged == true)
    #expect(try Data(contentsOf: parentFile) == parent)
    #expect(try Data(contentsOf: sectionFile) == section)
    #expect(try Data(contentsOf: f.flagsFile) == flags)
    #expect(try Data(contentsOf: f.scriptFile) == script)
}

@Test @MainActor func legacyOBSCountChecksOtherShotsButNotClearlySeparateRecords() throws {
    let f = try ChecklistFixture()
    defer { f.clean() }
    let shots = (0..<7).map { Shot(title: "Old \($0)", line: "", framing: "", light: "", seconds: 5) }
    let script = try JSONEncoder().encode(Script(title: "Old plan", look: "", shots: shots))
    try script.write(to: f.scriptFile)
    try FileManager.default.createDirectory(at: f.takes, withIntermediateDirectories: true)
    let fixtures: [(Int, String, String, String, Double, Double)] = [
        (0, "manual", "obs", "stopped", 100, 200),
        (1, "directed", "obs", "marked", 120, 130), // May belong to shot 0's recording.
        (2, "manual", "obs", "stopped", 300, 350), // Separate from every marked section.
        (3, "timed", "obs", "marked", 500, 510),
        (4, "manual", "card", "stopped", 100, 200), // Overlap alone is not an OBS parent.
        (5, "manual", "obs", "stopped", 700, 800),
        (6, "timed", "obs", "cancelled", 710, 720) // Not a confirmed marked section.
    ]
    var files: [(URL, Data)] = []
    for (index, owner, destination, outcome, start, end) in fixtures {
        let id = UUID(), file = f.takes.appendingPathComponent(id.uuidString + ".json")
        let bytes = try oldChecklistJournal(id: id, shotID: shots[index].id, owner: owner,
                                            destination: destination, outcome: outcome, started: start, ended: end)
        try bytes.write(to: file)
        files.append((file, bytes))
    }
    let d = f.director()
    #expect(d.historyProblem == nil && d.legacyOBSCountIsUncertain(for: shots[0].id))
    #expect(shots.dropFirst().allSatisfy { !d.legacyOBSCountIsUncertain(for: $0.id) })
    #expect(shots.allSatisfy { d.attempts(for: $0.id).count == 1 })
    #expect(try Data(contentsOf: f.scriptFile) == script)
    for (file, bytes) in files { #expect(try Data(contentsOf: file) == bytes) }
}

@Test @MainActor func legacyOBSUnknownTimesAndMixedVersionsStayUncertainWithoutMixingDemo() throws {
    let shotID = UUID(), parentID = UUID(), sectionID = UUID()
    let parentBytes = try oldChecklistJournal(id: parentID, shotID: shotID, owner: "manual", outcome: "recording",
                                              started: 100) // Previous process never recorded an end.
    let oldSection = try oldChecklistJournal(id: sectionID, shotID: shotID, owner: "timed", outcome: "marked",
                                             started: 120, ended: 130)
    let sectionObject = try JSONSerialization.jsonObject(with: oldSection)
    var sectionFields = try #require(sectionObject as? [String: Any])
    sectionFields["created"] = 110 // A newer unlinked section may follow an older app session.
    let sectionBytes = try JSONSerialization.data(withJSONObject: sectionFields)
    let parent = try JSONDecoder().decode(TakeRecord.self, from: parentBytes)
    let section = try JSONDecoder().decode(TakeRecord.self, from: sectionBytes)
    let attempts = [ShotAttempt(record: parent, outcome: .unknown, flagged: false, countsAsAttempt: true),
                    ShotAttempt(record: section, outcome: .marked, flagged: false, countsAsAttempt: true)]
    #expect(ShotHistoryAmbiguity.legacyOBSCountIsUncertain(for: shotID, in: attempts, demoAttemptIDs: []))
    #expect(!ShotHistoryAmbiguity.legacyOBSCountIsUncertain(for: shotID, in: attempts, demoAttemptIDs: [sectionID]))

    // Reversed wall-clock timestamps cannot safely rule out an overlap either.
    let reversed = try JSONDecoder().decode(TakeRecord.self, from: oldChecklistJournal(
        id: UUID(), shotID: shotID, owner: "manual", outcome: "stopped", started: 300, ended: 200))
    let inconsistent = [ShotAttempt(record: reversed, outcome: .stopped, flagged: false, countsAsAttempt: true), attempts[1]]
    #expect(ShotHistoryAmbiguity.legacyOBSCountIsUncertain(for: shotID, in: inconsistent, demoAttemptIDs: []))
}

@Test @MainActor func currentUnlinkedOBSRecordsStayUncertainAfterRestart() async throws {
    let f = try ChecklistFixture()
    defer { f.clean() }
    let first = f.director()
    let shotID = try first.addShot(checklistFields("Opening"), expecting: first.scriptRevision)
    let ledger = try #require(try first.prepareTakeLedger(for: shotID))
    let start = Date(timeIntervalSince1970: 1_000)
    @MainActor func firstRoute(_ since: Date?) -> RecordingRoute {
        .init(destination: .obs, camera: first.camera.sessionID, recorder: first.obs.sessionID,
              format: first.obs.format.rawValue, since: since)
    }
    var parent = TakeCoordinator(route: firstRoute(nil), owner: .manual, shotID: shotID,
                                 title: "Opening", shotLedgerID: ledger)
    first.captureAttemptOrigin(parent.record)
    _ = try parent.arm(current: firstRoute(nil), cancelled: false)
    try first.reserveAttempt(parent.record)
    first.recordAttempt(parent.record)
    try parent.confirm(firstRoute(start), at: start, offset: 0)
    first.recordAttempt(parent.record)
    await first.historyStore.waitForWrites()
    try first.setTakeFlag(true, takeID: parent.record.id)
    await first.historyStore.waitForFlagWrites()
    let parentFile = f.takes.appendingPathComponent(parent.record.id.uuidString + ".json")
    let originalParent = try Data(contentsOf: parentFile)
    let originalFlags = try Data(contentsOf: f.flagsFile)

    // The app restarts while the same OBS file continues. The old coordinator
    // is gone, so a new section has no explicit parent despite the overlap.
    let reconnected = f.director()
    #expect(reconnected.attempts(for: shotID).first?.outcome == .unknown)
    let resumedLedger = try #require(try reconnected.prepareTakeLedger(for: shotID))
    #expect(resumedLedger == ledger)
    let rolling = RecordingRoute(destination: .obs, camera: reconnected.camera.sessionID,
                                 recorder: reconnected.obs.sessionID, format: reconnected.obs.format.rawValue,
                                 since: start)
    var section = TakeCoordinator(route: rolling, owner: .timed, shotID: shotID,
                                  title: "Opening", shotLedgerID: resumedLedger)
    reconnected.captureAttemptOrigin(section.record)
    _ = try section.arm(current: rolling, cancelled: false)
    try reconnected.reserveAttempt(section.record)
    reconnected.recordAttempt(section.record)
    try section.confirm(rolling, at: start.addingTimeInterval(20), offset: 20)
    reconnected.recordAttempt(section.record)
    _ = try section.requestStop(rolling, at: start.addingTimeInterval(25))
    reconnected.recordAttempt(section.record)
    reconnected.countCompletedTake(section)
    await reconnected.historyStore.waitForWrites()

    #expect(parent.record.created != nil && section.record.created != nil && section.record.parentTakeID == nil)
    #expect(reconnected.takeCount(for: shotID) == 2 && reconnected.takeCountIsUncertain(for: shotID))
    #expect(ShotChecklistRowState.rows(for: reconnected)[0].attemptCount == "Attempt count uncertain")
    let history = ShotChecklistHistoryRow.rows(reconnected.attempts(for: shotID), legacy: 0, countUncertain: true)
    #expect(history.count == 2 && history.allSatisfy { $0.name.hasPrefix("History record ") })

    let reopened = f.director()
    #expect(reopened.takeCountIsUncertain(for: shotID) && reopened.takeCount(for: shotID) == 2)
    #expect(reopened.attempts(for: shotID).first { $0.id == parent.record.id }?.flagged == true)
    #expect(reopened.attempts(for: shotID).first { $0.id == section.record.id }?.outcome == .marked)
    #expect(try Data(contentsOf: parentFile) == originalParent)
    #expect(try Data(contentsOf: f.flagsFile) == originalFlags)
}

@Test @MainActor func currentUnlinkedOBSOverlapRespectsEvidenceAndDemoIsolation() throws {
    let shotID = UUID(), otherShotID = UUID(), camera = UUID(), recorder = UUID()
    let start = Date(timeIntervalSince1970: 2_000)
    func route(_ since: Date?) -> RecordingRoute {
        .init(destination: .obs, camera: camera, recorder: recorder, format: "fixture", since: since)
    }
    var parent = TakeCoordinator(route: route(nil), owner: .manual, shotID: shotID, title: "Parent")
    _ = try parent.arm(current: route(nil), cancelled: false)
    try parent.confirm(route(start), at: start, offset: 0)
    func section(shot: UUID, parentID: UUID? = nil) throws -> TakeCoordinator {
        var take = TakeCoordinator(route: route(start), owner: .timed, shotID: shot,
                                   title: "Section", parentTakeID: parentID)
        _ = try take.arm(current: route(start), cancelled: false)
        try take.confirm(route(start), at: start.addingTimeInterval(20), offset: 20)
        _ = try take.requestStop(route(start), at: start.addingTimeInterval(25))
        return take
    }
    var unknown = parent
    unknown.uncertain() // A connection was lost while the OBS file could continue.
    let sameShot = try section(shot: shotID)
    let parentAttempt = ShotAttempt(record: unknown.record, outcome: .unknown, flagged: false, countsAsAttempt: true)
    func attempt(_ take: TakeCoordinator) -> ShotAttempt {
        ShotAttempt(record: take.record, outcome: take.record.outcome, flagged: false, countsAsAttempt: true)
    }
    #expect(unknown.record.created != nil && sameShot.record.created != nil)
    #expect(ShotHistoryAmbiguity.legacyOBSCountIsUncertain(for: shotID, in: [parentAttempt, attempt(sameShot)], demoAttemptIDs: []))
    #expect(!ShotHistoryAmbiguity.legacyOBSCountIsUncertain(for: shotID, in: [parentAttempt, attempt(sameShot)], demoAttemptIDs: [sameShot.record.id]))
    let otherShot = try section(shot: otherShotID)
    #expect(ShotHistoryAmbiguity.legacyOBSCountIsUncertain(for: shotID, in: [parentAttempt, attempt(otherShot)], demoAttemptIDs: []))
    let linked = try section(shot: shotID, parentID: parent.record.id)
    #expect(!ShotHistoryAmbiguity.legacyOBSCountIsUncertain(for: shotID, in: [parentAttempt, attempt(linked)], demoAttemptIDs: []))

    var finished = parent
    _ = try finished.requestStop(route(start), at: start.addingTimeInterval(5), explicit: true)
    try finished.confirmStop(route(nil), at: start.addingTimeInterval(5))
    #expect(!ShotHistoryAmbiguity.legacyOBSCountIsUncertain(for: shotID, in: [attempt(finished), attempt(sameShot)], demoAttemptIDs: []))
}

@Test @MainActor func checklistHistorySkipsUnsafeFilesAndProtectsUnreadableFlags() async throws {
    let f = try ChecklistFixture()
    defer { f.clean() }
    let d = f.director(), id = try d.addShot(checklistFields("Opening"), expecting: d.scriptRevision)
    let valid = try checklistTake(shotID: id, outcome: .unknown)
    d.recordAttempt(valid.record)
    await d.historyStore.waitForWrites()
    let malformed = f.takes.appendingPathComponent(UUID().uuidString + ".json")
    let oversized = f.takes.appendingPathComponent(UUID().uuidString + ".json")
    let link = f.takes.appendingPathComponent(UUID().uuidString + ".json")
    let target = f.directory.appendingPathComponent("unrelated.txt")
    let broken = Data("not JSON".utf8), original = Data("unrelated".utf8)
    try broken.write(to: malformed)
    let huge = Data(repeating: 65, count: TakeJournal.maximumRecordBytes + 1)
    try huge.write(to: oversized)
    try original.write(to: target)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    try Data("unrelated".utf8).write(to: f.takes.appendingPathComponent("notes.json"))
    let badFlags = Data("broken flags".utf8)
    try badFlags.write(to: f.flagsFile)
    let reopened = f.director()
    #expect(reopened.historyProblem != nil && !reopened.canFlagTakes)
    #expect(reopened.historyProblem?.contains("unavailable or omitted") == true)
    #expect(reopened.historyProblem?.contains("history scan reached its limit") == true)
    #expect(reopened.attempts(for: id).map(\.id) == [valid.record.id])
    #expect(throws: CameraError.self) { try reopened.setTakeFlag(true, takeID: valid.record.id) }
    #expect(try Data(contentsOf: malformed) == broken)
    #expect(try Data(contentsOf: oversized) == huge)
    #expect(try Data(contentsOf: target) == original)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target.path)
    #expect(try Data(contentsOf: f.flagsFile) == badFlags)
}

@Test @MainActor func checklistWritesAndReviewedReplacementAreTransactional() throws {
    let f = try ChecklistFixture()
    defer { f.clean() }
    let d = f.director()
    let first = try d.addShot(checklistFields("First"), expecting: d.scriptRevision)
    let second = try d.addShot(checklistFields("Second"), expecting: d.scriptRevision)
    let revision = d.scriptRevision
    try d.selectShot(id: first)
    try d.selectShot(id: second)
    #expect(d.scriptRevision != revision)
    let candidate = Script(title: "Reviewed", look: "", shots: [Shot(title: "New", line: "", framing: "", light: "", seconds: 3)])
    let old = d.script, oldIndex = d.shotIndex, original = try Data(contentsOf: f.scriptFile)
    #expect(throws: ShotPlanError.self) { try d.replaceReviewedScript(candidate, expecting: revision) }
    var checked = false
    #expect(throws: CancellationError.self) {
        try d.replaceReviewedScript(candidate, expecting: d.scriptRevision, beforeCommit: {
            checked = true
            throw CancellationError()
        })
    }
    #expect(checked && d.script == old && d.shotIndex == oldIndex)
    #expect(try Data(contentsOf: f.scriptFile) == original)
    #expect(throws: ShotPlanError.self) {
        try d.replaceReviewedScript(candidate, expecting: d.scriptRevision, beforeCommit: { throw ShotPlanError.stale })
    }
    d.busy = "Another operation"
    #expect(throws: ShotPlanError.self) { try d.replaceReviewedScript(candidate, expecting: d.scriptRevision) }
    d.busy = nil
    d.countdown = 1
    #expect(throws: ShotPlanError.self) { try d.replaceReviewedScript(candidate, expecting: d.scriptRevision) }
    d.countdown = nil
    var invalid = candidate
    invalid.shots[0].title = " \n "
    #expect(throws: ShotPlanError.self) { try d.replaceReviewedScript(invalid, expecting: d.scriptRevision) }
    #expect(d.script == old && d.shotIndex == oldIndex)
    #expect(try Data(contentsOf: f.scriptFile) == original)
    let external = original + Data("\n".utf8)
    #expect(throws: StudioStorage.Conflict.self) {
        try d.replaceReviewedScript(candidate, expecting: d.scriptRevision, beforeCommit: { try external.write(to: f.scriptFile) })
    }
    #expect(d.script == old && d.shotIndex == oldIndex && d.scriptUnreadable)
    #expect(try Data(contentsOf: f.scriptFile) == external)
}

@Test @MainActor func checklistConcurrentWindowsNeverOverwriteProgressOrFlags() async throws {
    let f = try ChecklistFixture()
    defer { f.clean() }
    let first = f.director(), id = try first.addShot(checklistFields("First"), expecting: first.scriptRevision)
    let take = try checklistTake(shotID: id, outcome: .unknown)
    first.recordAttempt(take.record)
    await first.historyStore.waitForWrites()
    let stale = f.director(), staleScript = stale.script
    try first.setTakeFlag(true, takeID: take.record.id)
    await first.historyStore.waitForFlagWrites()
    let flags = try Data(contentsOf: f.flagsFile)
    try stale.setTakeFlag(true, takeID: take.record.id)
    await stale.historyStore.waitForFlagWrites()
    #expect(stale.historyProblem?.contains("changed outside this window") == true)
    #expect(stale.historyStore.unsavedStatus == .needsAttention && !stale.canFlagTakes)
    #expect(stale.attempts(for: id).first?.flagged == false)
    #expect(try Data(contentsOf: f.flagsFile) == flags)
    try first.setShotDone(true, shotID: id)
    let scriptBytes = try Data(contentsOf: f.scriptFile)
    #expect(throws: StudioStorage.Conflict.self) { try stale.setShotDone(true, shotID: id) }
    #expect(stale.script == staleScript)
    #expect(try Data(contentsOf: f.scriptFile) == scriptBytes)
}

@Test @MainActor func reviewedPlanLeavesUnreadableAndUnwritableArchivesUntouched() throws {
    let unreadable = try ChecklistFixture()
    defer { unreadable.clean() }
    let damaged = Data("not a script".utf8)
    try damaged.write(to: unreadable.scriptFile)
    let blocked = unreadable.director()
    let replacement = Script(title: "Replacement", look: "", shots: [
        Shot(title: "New", line: "", framing: "", light: "", seconds: 3)
    ])
    #expect(throws: ShotPlanError.self) {
        try blocked.replaceReviewedScript(replacement, expecting: blocked.scriptRevision)
    }
    #expect(blocked.script == nil && blocked.scriptUnreadable)
    #expect(try Data(contentsOf: unreadable.scriptFile) == damaged)

    let unwritable = try ChecklistFixture()
    defer { unwritable.clean() }
    let d = unwritable.director()
    _ = try d.addShot(checklistFields("Original"), expecting: d.scriptRevision)
    let old = d.script, original = try Data(contentsOf: unwritable.scriptFile)
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: unwritable.directory.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: unwritable.directory.path) }
    // Elevated test runners can write despite mode bits; avoid a false result.
    if !FileManager.default.isWritableFile(atPath: unwritable.directory.path) {
        #expect(throws: (any Error).self) { try d.replaceReviewedScript(replacement, expecting: d.scriptRevision) }
        #expect(d.script == old)
        #expect(try Data(contentsOf: unwritable.scriptFile) == original)
    }
}

@Test @MainActor func checklistLeavesLegacyFieldsReadableWhileEditingOtherFields() throws {
    let f = try ChecklistFixture()
    defer { f.clean() }
    var legacy = Shot(title: "", line: String(repeating: "x", count: 5001), framing: "", light: "", seconds: 700)
    legacy.takes = 4
    let bytes = try JSONEncoder().encode(Script(title: "", look: "", shots: [legacy]))
    try bytes.write(to: f.scriptFile)
    let d = f.director()
    #expect(!d.scriptUnreadable && d.legacyUnloggedTakeCount(for: legacy.id) == 4)
    try d.setShotDone(true, shotID: legacy.id)
    var changed = ShotFields(legacy)
    changed.title = "New title"
    try d.editShot(id: legacy.id, fields: changed, expecting: d.scriptRevision)
    try d.editScript(title: "", look: "Changed look", expecting: d.scriptRevision)
    let reopened = f.director()
    #expect(reopened.shot?.id == legacy.id && reopened.shot?.takes == 4 && reopened.shot?.good == true)
    #expect(reopened.shot?.line == legacy.line && reopened.shot?.seconds == 700)
    #expect(reopened.shot?.title == "New title" && reopened.script?.look == "Changed look")
}

@Test @MainActor func checklistDialogueTimingUsesReaderWhitespaceAndPreservesLegacyEdits() throws {
    func line(_ count: Int) -> String {
        let separators = ["\n", "\t", "\u{00a0}", "\r\n", "\u{2028}"]
        return (0..<count).map { $0 == 0 ? "x" : separators[$0 % separators.count] + "x" }.joined()
    }
    let f = try ChecklistFixture()
    defer { f.clean() }
    let d = f.director()
    let boundary = ShotFields(title: "Boundary", line: line(1_380), framing: "", light: "", seconds: 3)
    for _ in 0..<6 { _ = try d.addShot(boundary, expecting: d.scriptRevision) }
    #expect(d.script?.shots.allSatisfy { $0.duration == 600 } == true)
    let before = d.script, beforeBytes = try Data(contentsOf: f.scriptFile)
    let tooLong = ShotFields(title: "Too long", line: line(1_381), framing: "", light: "", seconds: 3)
    #expect(throws: ShotPlanError.self) { _ = try d.addShot(tooLong, expecting: d.scriptRevision) }
    #expect(throws: ShotPlanError.self) { _ = try d.addShot(checklistFields("Over one hour"), expecting: d.scriptRevision) }
    #expect(d.script == before)
    #expect(try Data(contentsOf: f.scriptFile) == beforeBytes)

    let old = try ChecklistFixture()
    defer { old.clean() }
    var legacy = Shot(title: "Legacy", line: line(1_381), framing: "", light: "", seconds: 3)
    legacy.takes = 2
    try JSONEncoder().encode(Script(title: "Legacy plan", look: "", shots: [legacy])).write(to: old.scriptFile)
    let existing = old.director()
    var fields = ShotFields(legacy)
    fields.title = "Retitled"
    try existing.editShot(id: legacy.id, fields: fields, expecting: existing.scriptRevision)
    #expect(existing.shot?.line == legacy.line && existing.shot?.takes == 2)
    let saved = existing.script, savedBytes = try Data(contentsOf: old.scriptFile)
    fields.line += "\tmore"
    #expect(throws: ShotPlanError.self) {
        try existing.editShot(id: legacy.id, fields: fields, expecting: existing.scriptRevision)
    }
    #expect(existing.script == saved)
    #expect(try Data(contentsOf: old.scriptFile) == savedBytes)
}

@Test @MainActor func checklistRejectsStaleAndRepeatedDoneOrRetakeActions() throws {
    let f = try ChecklistFixture()
    defer { f.clean() }
    let d = f.director()
    let first = try d.addShot(checklistFields("First"), expecting: d.scriptRevision)
    let second = try d.addShot(checklistFields("Second"), expecting: d.scriptRevision)
    try d.selectShot(id: first)
    let originalRevision = d.scriptRevision
    try d.doneAndNext(expectedShotID: first, expecting: originalRevision)
    #expect(d.shot?.id == second && d.script?.shots[0].good == true && d.script?.shots[1].good == false)
    let afterDone = try Data(contentsOf: f.scriptFile)
    #expect(throws: ShotPlanError.self) {
        try d.doneAndNext(expectedShotID: first, expecting: originalRevision)
    }
    #expect(d.shot?.id == second && d.script?.shots[1].good == false)
    #expect(try Data(contentsOf: f.scriptFile) == afterDone)

    let retakeRevision = d.scriptRevision
    try d.retakeShot(expectedShotID: second, expecting: retakeRevision)
    #expect(d.shot?.id == second && d.scriptRevision != retakeRevision)
    #expect(throws: ShotPlanError.self) {
        try d.retakeShot(expectedShotID: second, expecting: retakeRevision)
    }
    try d.selectShot(id: first)
    #expect(throws: ShotPlanError.self) {
        try d.retakeShot(expectedShotID: second, expecting: d.scriptRevision)
    }
    #expect(d.shot?.id == first && !d.isRecording)
}

@Test @MainActor func checklistDemoStateAndLateCallbacksNeverLeakIntoLiveData() throws {
    let f = try ChecklistFixture()
    defer { f.clean() }
    let d = f.director(), id = try d.addShot(checklistFields("Live"), expecting: d.scriptRevision)
    let original = try Data(contentsOf: f.scriptFile), liveScript = d.script
    d.camera.startDemo()
    try #require(d.camera.demo)
    try d.setShotDone(true, shotID: id)
    let demoTake = try checklistTake(shotID: id, outcome: .unknown)
    d.recordAttempt(demoTake.record)
    try d.setTakeFlag(true, takeID: demoTake.record.id)
    _ = try d.addShot(checklistFields("Demo only"), expecting: d.scriptRevision)
    #expect(d.attempts(for: id).count == 1)
    #expect(try Data(contentsOf: f.scriptFile) == original)
    #expect(!FileManager.default.fileExists(atPath: f.flagsFile.path))
    d.camera.disconnect() // Simulates a driver leaving demo without Director.select.
    try #require(!d.camera.demo)
    d.save() // Restores the saved live snapshot before any autosave.
    #expect(d.script == liveScript && d.attempts(for: id).isEmpty)
    d.recordAttempt(demoTake.record) // A delayed demo callback is ignored.
    #expect(!FileManager.default.fileExists(atPath: f.takes.appendingPathComponent(demoTake.record.id.uuidString + ".json").path))
    try d.setShotDone(true, shotID: id)
    let reopened = f.director()
    #expect(reopened.shot?.good == true && reopened.script?.shots.count == 1)
    #expect(reopened.attempts(for: id).isEmpty && !FileManager.default.fileExists(atPath: f.flagsFile.path))
    let offline = f.director(offline: true)
    let offlineID = try offline.addShot(checklistFields("Offline"), expecting: offline.scriptRevision)
    let offlineTake = try checklistTake(shotID: offlineID, outcome: .unknown)
    offline.recordAttempt(offlineTake.record)
    try offline.setTakeFlag(true, takeID: offlineTake.record.id)
    #expect(offline.attempts(for: offlineID).first?.flagged == true)
    #expect(try Data(contentsOf: f.scriptFile) != original)
    #expect(f.director().script?.shots.count == 1)
}

@Test @MainActor func checklistContinuousOBSRetainsBothJournalsButCountsOnlyMarkedSection() async throws {
    let f = try ChecklistFixture()
    defer { f.clean() }
    let d = f.director(), id = try d.addShot(checklistFields("Opening"), expecting: d.scriptRevision)
    d.obs.state = .ready
    func route(_ since: Date?) -> RecordingRoute {
        .init(destination: .obs, camera: d.camera.sessionID, recorder: d.obs.sessionID,
              format: d.obs.format.rawValue, since: since)
    }
    var manual = TakeCoordinator(route: route(nil), owner: .manual, shotID: id, title: "Opening")
    _ = try manual.arm(current: route(nil), cancelled: false)
    d.obs.recording = true
    let began = try #require(d.obs.recordingSince)
    try manual.confirm(route(began), at: began, offset: 0)
    d.manualTake = manual
    d.recordAttempt(manual.record)
    #expect(d.canChangeShot && d.shotScrollStart == began)
    try d.retakeShot()
    #expect(d.shotScrollStart == nil && d.obs.recording && d.manualTakeWithMarkers == nil)
    d.countdown = 1
    #expect(!d.canChangeShot)
    #expect(throws: ShotPlanError.self) { try d.doneAndNext() }
    d.countdown = nil
    var section = TakeCoordinator(route: route(began), owner: .timed, shotID: id, title: "Opening",
                                  parentTakeID: manual.record.id)
    let startsRecorder = try section.arm(current: route(began), cancelled: false)
    #expect(!startsRecorder)
    try section.confirm(route(began), at: began.addingTimeInterval(2), offset: 2)
    d.recordAttempt(section.record)
    let stopsRecorder = try section.requestStop(route(began), at: began.addingTimeInterval(5))
    #expect(!stopsRecorder)
    d.recordAttempt(section.record)
    d.countCompletedTake(section)
    #expect(d.obs.recording && d.manualTakeWithMarkers == manual.record.id)
    #expect(d.attempts(for: id).count == 2 && d.takeCount(for: id) == 1)
    #expect(!d.legacyOBSCountIsUncertain(for: id))
    #expect(d.attempts(for: id).first { $0.id == manual.record.id }?.countsAsAttempt == false)
    #expect(d.attempts(for: id).first { $0.id == section.record.id }?.countsAsAttempt == true)
    _ = try manual.requestStop(route(began), at: began.addingTimeInterval(6), explicit: true)
    d.obs.recording = false
    try manual.confirmStop(route(nil), at: began.addingTimeInterval(7))
    d.recordAttempt(manual.record)
    d.countCompletedTake(manual)
    await d.historyStore.waitForWrites()
    #expect(d.shot?.takes == 1)
    let reopened = f.director()
    #expect(reopened.attempts(for: id).count == 2 && reopened.takeCount(for: id) == 1)
    #expect(!reopened.legacyOBSCountIsUncertain(for: id))
    #expect(reopened.attempts(for: id).first { $0.id == section.record.id }?.record.parentTakeID == manual.record.id)
}

@Test @MainActor func linkedOBSSectionOnAnotherShotKeepsParentCountAndReaderBehavior() async throws {
    let f = try ChecklistFixture()
    defer { f.clean() }
    let d = f.director()
    let first = try d.addShot(checklistFields("First"), expecting: d.scriptRevision)
    let second = try d.addShot(checklistFields("Second"), expecting: d.scriptRevision)
    try d.selectShot(id: first)
    d.obs.state = .ready
    func route(_ since: Date?) -> RecordingRoute {
        .init(destination: .obs, camera: d.camera.sessionID, recorder: d.obs.sessionID,
              format: d.obs.format.rawValue, since: since)
    }
    var manual = TakeCoordinator(route: route(nil), owner: .manual, shotID: first, title: "First")
    _ = try manual.arm(current: route(nil), cancelled: false)
    d.obs.recording = true
    let began = try #require(d.obs.recordingSince)
    try manual.confirm(route(began), at: began, offset: 0)
    d.manualTake = manual
    d.recordAttempt(manual.record)
    try d.selectShot(id: second)

    var section = TakeCoordinator(route: route(began), owner: .timed, shotID: second, title: "Second",
                                  parentTakeID: manual.record.id)
    let startsRecorder = try section.arm(current: route(began), cancelled: false)
    #expect(!startsRecorder)
    try section.confirm(route(began), at: began.addingTimeInterval(2), offset: 2)
    let stopsRecorder = try section.requestStop(route(began), at: began.addingTimeInterval(5))
    #expect(!stopsRecorder)
    d.recordAttempt(section.record)
    d.countCompletedTake(section)
    #expect(d.manualTakeWithMarkers == manual.record.id && d.manualTakeWithSameShotMarkers == nil)
    #expect(d.attempts(for: first).first?.countsAsAttempt == true)
    #expect(d.takeCount(for: first) == 1 && d.takeCount(for: second) == 1)
    #expect(!d.legacyOBSCountIsUncertain(for: first) && !d.legacyOBSCountIsUncertain(for: second))

    try d.selectShot(id: first)
    d.suppressedManualOBSClock = nil // Verify the separate marker-driven reader rule.
    #expect(d.shotScrollStart == nil && d.obs.recording)
    let stopsManual = try manual.requestStop(route(began), at: began.addingTimeInterval(6), explicit: true)
    #expect(stopsManual)
    d.obs.recording = false
    try manual.confirmStop(route(nil), at: began.addingTimeInterval(7))
    d.recordAttempt(manual.record)
    d.countCompletedTake(manual)
    await d.historyStore.waitForWrites()
    #expect(d.script?.shots.map(\.takes) == [1, 1])
    let reopened = f.director()
    #expect(reopened.script?.shots.map(\.takes) == [1, 1])
    #expect(reopened.takeCount(for: first) == 1 && reopened.takeCount(for: second) == 1)
    #expect(reopened.attempts(for: first).first?.countsAsAttempt == true)
    #expect(reopened.attempts(for: second).first?.record.parentTakeID == manual.record.id)
}

@Test @MainActor func timedMarkerJoinsConfirmedExternalOBSWithoutChangingDestination() async throws {
    let f = try ChecklistFixture()
    defer { f.clean() }
    var requests: [String] = []
    let obs = OBS(transport: { name, _ in
        requests.append(name)
        throw CameraError("Unexpected OBS command in the fixture.")
    })
    let d = f.director(obs: obs)
    await d.camera.select(.fuji, connect: false) // A disconnected card-preferring source.
    obs.state = .ready
    obs.recording = true
    #expect(!d.targetsOBS && !d.preferOBS && d.canJoinOBSSection && d.canStartTake)
    let confirmedStart = obs.recordingSince
    obs.recordingSince = nil
    #expect(!d.canJoinOBSSection && !d.canStartTake)
    obs.recordingSince = confirmedStart
    obs.streaming = true
    #expect(!d.canJoinOBSSection && !d.canStartTake)
    obs.streaming = false
    obs.commandInFlight = true
    #expect(!d.canJoinOBSSection && !d.canStartTake)
    obs.commandInFlight = false
    obs.recordingUnknown = true
    #expect(!d.canJoinOBSSection && !d.canStartTake)
    obs.recordingUnknown = false
    d.runShot(directed: false)
    #expect(d.task != nil && !d.preferOBS)
    d.stopEverything() // Cancel before a marker is armed; OBS must keep rolling.
    await d.task?.value
    #expect(obs.recording && requests.isEmpty && !d.preferOBS)

    let demo = f.director()
    demo.camera.startDemo()
    demo.obs.state = .ready
    demo.obs.recording = true
    #expect(demo.persists && demo.camera.demo && !demo.canJoinOBSSection && !demo.canStartTake)
    await demo.camera.finish()
    await d.camera.finish()
}
