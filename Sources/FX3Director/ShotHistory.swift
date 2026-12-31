import Foundation
import StudioCore

/// A journal entry is evidence, not a verdict on whether the shot is done.
/// An unfinished entry from an earlier app session has an unknown outcome;
/// its original journal is left exactly as it was found.
struct ShotAttempt: Identifiable, Equatable {
    let record: TakeRecord
    let outcome: TakeRecord.Outcome
    let flagged: Bool
    /// The enclosing continuous OBS file remains visible, but is not another
    /// attempt for its shot after a section for that shot was marked.
    let countsAsAttempt: Bool
    var id: UUID { record.id }
}

enum ShotHistoryAmbiguity {
    /// Old journals did not store the enclosing OBS take ID, and newer ones can
    /// also lack it after a reconnect or restart. A marked section may have
    /// belonged to a manual recording, even if another shot was selected. This
    /// only identifies uncertainty; it never links or changes either record.
    static func legacyOBSCountIsUncertain(for shotID: UUID, in attempts: [ShotAttempt],
                                          demoAttemptIDs: Set<UUID>) -> Bool {
        let sections = attempts.filter {
            $0.record.destination == .obs && $0.record.owner != .manual &&
                $0.record.outcome == .marked && $0.record.parentTakeID == nil
        }
        return attempts.contains { parent in
            guard parent.countsAsAttempt, parent.record.shotID == shotID,
                  parent.record.destination == .obs, parent.record.owner == .manual else { return false }
            return sections.contains { section in
                // A continuous OBS recording can outlive the app's in-memory
                // ownership even when both journals use the current format.
                guard demoAttemptIDs.contains(parent.id) == demoAttemptIDs.contains(section.id) else { return false }
                return !definitelyDisjoint(parent.record, section.record)
            }
        }
    }

    /// Times can rule out an obvious overlap, but do not prove a relationship.
    /// Missing or inconsistent timestamps keep the possibility open.
    private static func definitelyDisjoint(_ first: TakeRecord, _ second: TakeRecord) -> Bool {
        guard let firstStart = first.started, let firstEnd = first.ended, firstStart <= firstEnd,
              let secondStart = second.started, let secondEnd = second.ended, secondStart <= secondEnd else { return false }
        return firstEnd < secondStart || secondEnd < firstStart
    }
}

private struct TakeFlagArchive: Codable, Equatable, Sendable {
    let version: Int
    let flagged: [UUID]
}

struct TakeFlagWriteReport: Sendable {
    enum Result: Sendable {
        case saved
        case conflict(String)
        case uncertain(String)
        case cleanupFailed(String)
        case failed(String)
    }

    let token: UUID
    let result: Result
}

/// The already-loaded archive, including its expected bytes and uncertain-write
/// quarantine, belongs to this one worker after startup. The main actor admits
/// only one flag change at a time, so a failure cannot be bypassed by work that
/// was queued before its acknowledgement arrived.
private final class TakeFlagWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "FX3Director.take-flags", qos: .utility)
    private let archive: StudioStorage.ArchiveFile
    private let testHook: ((StudioStorage.ArchiveFile.WriteStage) throws -> Void)?

    init(archive: StudioStorage.ArchiveFile,
         testHook: ((StudioStorage.ArchiveFile.WriteStage) throws -> Void)?) {
        self.archive = archive
        self.testHook = testHook
    }

    func submit(_ flags: Set<UUID>, token: UUID,
                completion: @escaping @MainActor @Sendable (TakeFlagWriteReport) -> Void) {
        queue.async { [self] in
            let result: TakeFlagWriteReport.Result
            do {
                let value = TakeFlagArchive(version: 1, flagged: flags.sorted { $0.uuidString < $1.uuidString })
                if let testHook { try archive.saveForTesting(value, testHook: testHook) }
                else { try archive.compareAndSave(value) }
                result = .saved
            } catch let conflict as StudioStorage.Conflict {
                result = .conflict(conflict.localizedDescription)
            } catch let uncertain as StudioStorage.ArchiveFile.WriteMayHaveChanged {
                result = .uncertain(uncertain.localizedDescription)
            } catch let cleanup as StudioStorage.ArchiveFile.CandidateCleanupFailed {
                result = .cleanupFailed(cleanup.localizedDescription)
            } catch {
                result = .failed(error.localizedDescription)
            }
            let report = TakeFlagWriteReport(token: token, result: result)
            DispatchQueue.main.async { completion(report) }
        }
    }

    /// Only isolated tests wait on this barrier; recorder paths never do.
    func waitUntilDrained() async {
        await withCheckedContinuation { continuation in
            queue.async { DispatchQueue.main.async { continuation.resume() } }
        }
    }
}

/// Keeps flags separate from the recorder's journal so a flag in another
/// window cannot be erased by the recording or a later AI review finishing.
@MainActor final class ShotHistoryStore {
    static let unverifiedUpdateMessage = "Some local take-log updates could not be confirmed. Check Application Support."
    nonisolated static let pendingUpdateMessage = "Saving local take logs in the background. Keep FX3 Director open until saving finishes."
    static let pendingFlagMessage = "Saving the take-flag change. The display updates after saving is confirmed. Keep FX3 Director open."
    static let fullQueueMessage = "The take-log save queue is full. The latest updates remain in memory and will be retried; intermediate updates may not be saved. Keep FX3 Director open."
    static let explicitRetryLimit = 16

    enum UnsavedStatus: Equatable {
        case saving, needsAttention

        var activityMessage: String {
            switch self {
            case .saving:
                return "Saving take history or a flag change in the background. Keep FX3 Director open until saving finishes."
            case .needsAttention:
                return "Some take-history or flag changes need attention. Keep FX3 Director open and check Director take history."
            }
        }

        var quitTitle: String {
            switch self {
            case .saving: return "Take history or flags are still saving"
            case .needsAttention: return "Take history or flags need attention"
            }
        }

        var quitExplanation: String {
            switch self {
            case .saving:
                return "Keep FX3 Director open until saving finishes. Quitting now may lose take-log updates or leave a flag change unconfirmed."
            case .needsAttention:
                return "Some take-log updates or a flag change could not be saved or confirmed. Check Director take history and its warnings before quitting."
            }
        }
    }

    struct State {
        var records: [UUID: TakeRecord] = [:]
        var live: Set<UUID> = []
        var flags: Set<UUID> = []
        var failedWrites: Set<UUID> = []
        var movedWrites: Set<UUID> = []
        /// Only the latest submitted version may clear a pending or failed
        /// status. Earlier uncertain results are still retained separately.
        var latestWrites: [UUID: UUID] = [:]
        var pendingWrites: [UUID: UUID] = [:]
        /// Only the newest in-memory version is retried after a full queue.
        var dirtyWrites: [UUID] = []
        /// Guidance for the current failed write clears after a successful retry.
        var writeWarnings: [UUID: String] = [:]
        /// Post-install uncertainty survives retries and demo snapshot restores.
        var recoveryWarnings: [UUID: Set<String>] = [:]
    }

    private let writer: TakeJournalWriter
    private var flagWriter: TakeFlagWriter?
    private struct FlagIntent {
        let id: UUID
        let flags: Set<UUID>
        let takeID: UUID
        let flagged: Bool
        let title: String
    }
    private var pendingFlagWrite: (token: UUID, intent: FlagIntent)?
    /// Retain the proposed snapshot until it is verified or explicitly
    /// discarded. Its shot row may disappear while a save is in flight.
    private var failedFlagIntent: FlagIntent?
    private var confirmedFlagPublicationProblem = false
    private var state = State()
    private var journalsProblem: String?
    private var journalCleanupProblem: String?
    private var flagsProblem: String?
    private var flagsWriteProblem: String?
    private var flagsCleanupProblem: String?
    /// Avoid repeatedly choosing the same persistent failures while other
    /// failed records are waiting for their first explicit retry.
    private var explicitlyRetried = Set<UUID>()
    /// A quit confirmation applies only to the set of updates the operator
    /// saw, not a newer update queued while the camera is shutting down.
    private(set) var writeRevision = UUID()

    /// Director can also apply a live acknowledgement to its pre-demo snapshot.
    /// Standalone stores apply reports directly to their own state.
    var onWrite: (@MainActor (TakeJournalWriteReport) -> Void)?
    /// Director directs a verified live flag into its saved pre-demo snapshot.
    var onFlagWrite: (@MainActor (TakeFlagWriteReport) -> Void)?

    init(directory: URL, journal: TakeJournal, enabled: Bool,
         queueLimit: Int = TakeJournalWriter.defaultLimit,
         testHook: ((TakeJournal.WriteStage) throws -> Void)? = nil,
         flagTestHook: ((StudioStorage.ArchiveFile.WriteStage) throws -> Void)? = nil) {
        writer = TakeJournalWriter(journal: journal, limit: queueLimit, testHook: testHook)
        if enabled {
            do {
                let contents = try journal.readAll()
                for record in contents.records { state.records[record.id] = record }
                if contents.hasUnreadableFiles {
                    journalsProblem = "Some take logs may be unavailable or omitted because a log could not be read or the history scan reached its limit. Attempt counts may be uncertain. The original files are unchanged."
                }
            } catch {
                journalsProblem = "Could not open the local take history. The original files are unchanged."
            }
        }
        // Startup is the last main-actor access to this journal. The worker
        // exclusively owns its mutable state after this initializer returns.
        journalCleanupProblem = journal.cleanupProblem
        guard enabled else { return }
        let flagsFile = StudioStorage.ArchiveFile(directory.appendingPathComponent("take-flags.v1.json"),
                                                  maximumBytes: TakeJournal.maximumRecordBytes)
        do {
            if let stored = try flagsFile.load(TakeFlagArchive.self) {
                guard stored.version == 1, Set(stored.flagged).count == stored.flagged.count else {
                    throw CameraError("Invalid take flags.")
                }
                state.flags = Set(stored.flagged)
            }
            flagWriter = TakeFlagWriter(archive: flagsFile, testHook: flagTestHook)
        } catch {
            flagsProblem = "Could not open take-flags.v1.json. The original file is unchanged."
        }
    }

    var canSaveFlags: Bool {
        flagsProblem == nil && flagWriter != nil && pendingFlagWrite == nil && failedFlagIntent == nil
    }
    var flagWritePending: Bool { pendingFlagWrite != nil }
    var failedFlagChangeID: UUID? { failedFlagIntent?.id }
    var failedFlagChangeDescription: String? {
        guard let intent = failedFlagIntent else { return nil }
        let words = intent.title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let title = words.isEmpty ? "Untitled take" : String(words.prefix(80)) + (words.count > 80 ? "…" : "")
        let action = intent.flagged ? "Flag" : "Clear flag for"
        return "\(action) \(title) · take \(intent.takeID.uuidString)"
    }
    var hasRecoverableFlagFailure: Bool { failedFlagIntent != nil && flagsProblem == nil && flagWriter != nil }
    var canResolveFlagFailure: Bool { hasRecoverableFlagFailure && pendingFlagWrite == nil }
    /// Only unsaved writes block an unattended quit. Existing incomplete
    /// history and sticky recovery guidance are still reported separately.
    var unsavedStatus: UnsavedStatus? {
        if confirmedFlagPublicationProblem || (failedFlagIntent != nil && pendingFlagWrite == nil) ||
            !state.dirtyWrites.isEmpty ||
            state.failedWrites.contains(where: { state.pendingWrites[$0] == nil }) {
            return .needsAttention
        }
        if pendingFlagWrite != nil || !state.pendingWrites.isEmpty { return .saving }
        return nil
    }

    /// Name the affected kind when only one worker needs attention; the quit
    /// risk still aggregates both so neither can be missed during a modal.
    var unsavedActivityMessage: String? {
        guard let status = unsavedStatus else { return nil }
        let flags = pendingFlagWrite != nil || failedFlagIntent != nil || confirmedFlagPublicationProblem
        let logs = !state.pendingWrites.isEmpty || !state.failedWrites.isEmpty || !state.dirtyWrites.isEmpty
        if flags && !logs {
            return status == .saving ? Self.pendingFlagMessage :
                "A take-flag change needs attention. Keep FX3 Director open and check Director take history."
        }
        if logs && !flags {
            return status == .saving ? Self.pendingUpdateMessage :
                "Some take-log updates are not yet saved. Keep FX3 Director open and check Director take history."
        }
        return status.activityMessage
    }

    var recordsIncomplete: Bool {
        journalsProblem != nil || !state.pendingWrites.isEmpty || !state.failedWrites.isEmpty ||
            !state.dirtyWrites.isEmpty || !state.movedWrites.isEmpty || !state.recoveryWarnings.isEmpty
    }

    var problem: String? {
        let writeProblem = state.failedWrites.isEmpty ? nil : Self.unverifiedUpdateMessage
        let pendingProblem = state.pendingWrites.isEmpty ? nil : Self.pendingUpdateMessage
        let pendingFlagProblem = pendingFlagWrite == nil ? nil : Self.pendingFlagMessage
        let warnings = Array(Set(state.recoveryWarnings.values.flatMap { $0 } + Array(state.writeWarnings.values))).sorted()
        let problems = [journalsProblem, flagsProblem, flagsWriteProblem, flagsCleanupProblem,
                        pendingFlagProblem, pendingProblem, writeProblem, journalCleanupProblem].compactMap { $0 } + warnings
        return problems.isEmpty ? nil : problems.joined(separator: " ")
    }

    var attempts: [ShotAttempt] {
        let markedParents = Set(state.records.values.compactMap { record -> UUID? in
            guard record.outcome == .marked, record.destination == .obs,
                  record.owner != .manual, let shotID = record.shotID, let id = record.parentTakeID,
                  let parent = state.records[id], parent.owner == .manual,
                  parent.destination == .obs, parent.shotID == shotID else { return nil }
            return id
        })
        return state.records.values.map { record in
            let unfinished = record.outcome == .starting || record.outcome == .recording
            let outcome: TakeRecord.Outcome = unfinished && !state.live.contains(record.id) ? .unknown : record.outcome
            return ShotAttempt(record: record, outcome: outcome, flagged: state.flags.contains(record.id),
                               countsAsAttempt: !markedParents.contains(record.id))
        }.sorted { a, b in
            let first = a.record.created ?? a.record.started ?? a.record.ended ?? .distantPast
            let second = b.record.created ?? b.record.started ?? b.record.ended ?? .distantPast
            return first == second ? a.id.uuidString < b.id.uuidString : first < second
        }
    }

    func snapshot() -> State { state }
    func restore(_ saved: State) { state = saved }

    /// Call for each lifecycle transition. Publish in memory immediately and
    /// enqueue persistent writes in order, without waiting for disk or a file
    /// coordinator. The injected writer is a synchronous unit-test seam only.
    func record(_ record: TakeRecord, persist: Bool, writer: ((TakeRecord) throws -> Void)? = nil) {
        state.records[record.id] = record
        if record.outcome == .starting || record.outcome == .recording { state.live.insert(record.id) }
        else { state.live.remove(record.id) }
        guard persist else { return }
        writeRevision = UUID()
        let token = UUID()
        state.latestWrites[record.id] = token
        state.pendingWrites[record.id] = token
        if let writer {
            let result: TakeJournalWriteReport.Result
            do { try writer(record); result = .saved }
            catch { result = TakeJournalWriteReport.failure(error) }
            apply(TakeJournalWriteReport(id: record.id, token: token, result: result, cleanupProblem: nil))
        } else {
            _ = submit(record, token: token, into: &state)
        }
    }

    @discardableResult private func submit(_ record: TakeRecord, token: UUID, into target: inout State) -> Bool {
        target.pendingWrites[record.id] = token
        if writer.submit(record, token: token, completion: { [weak self] report in
            guard let self else { return }
            if let onWrite = self.onWrite { onWrite(report) }
            else {
                self.apply(report)
                self.retryDirtyWrites()
            }
        }) {
            target.dirtyWrites.removeAll { $0 == record.id }
            return true
        }
        target.pendingWrites.removeValue(forKey: record.id)
        if !target.dirtyWrites.contains(record.id) { target.dirtyWrites.append(record.id) }
        target.failedWrites.insert(record.id)
        target.writeWarnings[record.id] = Self.fullQueueMessage
        return false
    }

    /// A completion frees a queue slot. Retry only the newest snapshot for each
    /// dirty ID, behind already-admitted work; never wait for a slot on Stop.
    @discardableResult func retryDirtyWrites(into target: inout State) -> [UUID] {
        var retried: [UUID] = []
        for id in target.dirtyWrites {
            guard let record = target.records[id], let token = target.latestWrites[id] else {
                target.dirtyWrites.removeAll { $0 == id }
                continue
            }
            guard submit(record, token: token, into: &target) else { break }
            retried.append(id)
        }
        return retried
    }

    func retryDirtyWrites() { _ = retryDirtyWrites(into: &state) }

    /// A full queue already has its own automatic retry path. Give it priority
    /// over explicit retries, and never duplicate an accepted latest version.
    var canRetryFailedWrites: Bool {
        guard state.dirtyWrites.isEmpty else { return false }
        return state.failedWrites.contains { id in
            state.pendingWrites[id] == nil && state.records[id] != nil && state.latestWrites[id] != nil
        }
    }

    /// Retry a bounded batch of the latest failed snapshots once per press.
    /// Work joins the same FIFO and uses the same journal, so expected bytes,
    /// the pinned directory and uncertain-write quarantine are not reset.
    /// If the queue fills, its normal dirty-write path keeps the last rejected
    /// snapshot and resumes it when an accepted job completes.
    @discardableResult func retryFailedWrites() -> Int {
        guard canRetryFailedWrites else { return 0 }
        func candidates() -> [UUID] {
            Array(state.failedWrites.lazy.filter { id in
                !self.explicitlyRetried.contains(id) && self.state.pendingWrites[id] == nil &&
                    self.state.records[id] != nil && self.state.latestWrites[id] != nil
            }.prefix(Self.explicitRetryLimit))
        }
        var selected = candidates()
        if selected.isEmpty {
            explicitlyRetried.removeAll()
            selected = candidates()
        }
        guard !selected.isEmpty else { return 0 }
        writeRevision = UUID()
        var attempted = 0
        for id in selected {
            guard let record = state.records[id] else { continue }
            let token = UUID()
            state.latestWrites[id] = token
            explicitlyRetried.insert(id)
            attempted += 1
            if !submit(record, token: token, into: &state) { break }
        }
        return attempted
    }

    /// Sticky recovery guidance is retained even for an older acknowledgement.
    /// Ordinary failures and successes affect only the latest queued version.
    private static func apply(_ report: TakeJournalWriteReport, to state: inout State) {
        if case .failed(let description, let moved, let uncertain) = report.result {
            if moved { state.movedWrites.insert(report.id) }
            if (moved || uncertain), let description {
                state.recoveryWarnings[report.id, default: []].insert(description)
            }
        }
        guard state.latestWrites[report.id] == report.token else { return }
        state.pendingWrites.removeValue(forKey: report.id)
        switch report.result {
        case .saved:
            state.failedWrites.remove(report.id)
            state.writeWarnings.removeValue(forKey: report.id)
        case .failed(let description, let moved, let uncertain):
            state.failedWrites.insert(report.id)
            if moved || uncertain { state.writeWarnings.removeValue(forKey: report.id) }
            else { state.writeWarnings[report.id] = description }
        }
    }

    func apply(_ report: TakeJournalWriteReport) {
        if let warning = report.cleanupProblem { journalCleanupProblem = warning }
        let isLatest = state.latestWrites[report.id] == report.token
        Self.apply(report, to: &state)
        if case .failed(_, let moved, let uncertain) = report.result, isLatest || moved || uncertain {
            // A newly failed or quarantined log is a materially changed quit
            // risk even if a different flag or log already needed attention.
            writeRevision = UUID()
        }
        if isLatest, case .saved = report.result { explicitlyRetried.remove(report.id) }
    }

    func apply(_ report: TakeJournalWriteReport, into snapshot: inout State) {
        Self.apply(report, to: &snapshot)
    }

    /// Only tests wait for the worker; recording and Stop never do. A report
    /// may enqueue a dirty retry after the first barrier, so drain again until
    /// the latest accepted versions have acknowledged.
    func waitForWrites() async {
        repeat { await waitForJournalWrites(); await waitForFlagWrites() }
        while !state.pendingWrites.isEmpty || pendingFlagWrite != nil
    }

    /// Separate barriers let tests hold either worker without waiting for it
    /// while inspecting the other. They are not used by production paths.
    func waitForJournalWrites() async {
        repeat { await writer.waitUntilDrained() } while !state.pendingWrites.isEmpty
    }

    /// A flag save never queues another flag save. The barrier also waits for
    /// its main-actor acknowledgement to publish the confirmed state.
    func waitForFlagWrites() async {
        while pendingFlagWrite != nil {
            guard let flagWriter else { return }
            await flagWriter.waitUntilDrained()
        }
    }

    var isIdleForTests: Bool {
        state.pendingWrites.isEmpty && state.dirtyWrites.isEmpty && pendingFlagWrite == nil && writer.isIdleForTests
    }

    /// Merge only live evidence and write status into the pre-demo snapshot;
    /// temporary demo flags and other demo records remain isolated.
    func copyRecord(_ id: UUID, into saved: inout State) {
        if let record = state.records[id] { saved.records[id] = record }
        if state.live.contains(id) { saved.live.insert(id) } else { saved.live.remove(id) }
        if state.failedWrites.contains(id) { saved.failedWrites.insert(id) } else { saved.failedWrites.remove(id) }
        if state.movedWrites.contains(id) { saved.movedWrites.insert(id) }
        saved.latestWrites[id] = state.latestWrites[id]
        saved.pendingWrites[id] = state.pendingWrites[id]
        if state.dirtyWrites.contains(id) {
            if !saved.dirtyWrites.contains(id) { saved.dirtyWrites.append(id) }
        } else { saved.dirtyWrites.removeAll { $0 == id } }
        saved.writeWarnings[id] = state.writeWarnings[id]
        if let warnings = state.recoveryWarnings[id] { saved.recoveryWarnings[id, default: []].formUnion(warnings) }
    }

    /// Mirror only live write status during demo; never replace a record or flag.
    func copyWriteStatus(_ id: UUID, from saved: State) {
        guard state.records[id] != nil else { return }
        state.latestWrites[id] = saved.latestWrites[id]
        state.pendingWrites[id] = saved.pendingWrites[id]
        if saved.failedWrites.contains(id) { state.failedWrites.insert(id) } else { state.failedWrites.remove(id) }
        if saved.movedWrites.contains(id) { state.movedWrites.insert(id) }
        if saved.dirtyWrites.contains(id) {
            if !state.dirtyWrites.contains(id) { state.dirtyWrites.append(id) }
        } else { state.dirtyWrites.removeAll { $0 == id } }
        state.writeWarnings[id] = saved.writeWarnings[id]
        if let warnings = saved.recoveryWarnings[id] { state.recoveryWarnings[id, default: []].formUnion(warnings) }
    }

    func setFlag(_ flagged: Bool, takeID: UUID, persist: Bool) throws {
        guard let take = state.records[takeID] else { throw CameraError("This take is no longer available.") }
        // A same-value request is not a verified no-op when the prior write
        // may have installed different flags on disk.
        if persist, let flagsProblem { throw CameraError(flagsProblem) }
        if persist, pendingFlagWrite != nil {
            throw CameraError("A take-flag change is still saving. Wait for it to finish and try again.")
        }
        if persist, failedFlagIntent != nil {
            throw CameraError("Resolve the previous flag change before changing another flag.")
        }
        guard state.flags.contains(takeID) != flagged else { return }
        var updated = state.flags
        if flagged { updated.insert(takeID) } else { updated.remove(takeID) }
        if persist {
            guard let flagWriter else { throw CameraError("Take flags are unavailable for saving.") }
            submitFlagWrite(FlagIntent(id: UUID(), flags: updated, takeID: takeID,
                                       flagged: flagged, title: take.title), using: flagWriter)
        } else {
            state.flags = updated
        }
    }

    private func submitFlagWrite(_ intent: FlagIntent, using flagWriter: TakeFlagWriter) {
        let token = UUID()
        writeRevision = UUID()
        pendingFlagWrite = (token, intent)
        flagWriter.submit(intent.flags, token: token) { [weak self] report in
            guard let self else { return }
            if let onFlagWrite = self.onFlagWrite { onFlagWrite(report) }
            else if let flags = self.finishFlagWrite(report) { self.state.flags = flags }
        }
    }

    /// Retry only the retained intent, using the original archive and all of
    /// its conflict and uncertain-write checks. Never retry implicitly.
    @discardableResult func retryFailedFlagWrite(expecting id: UUID) -> Bool {
        guard canResolveFlagFailure, let intent = failedFlagIntent, intent.id == id, let flagWriter else { return false }
        submitFlagWrite(intent, using: flagWriter)
        return true
    }

    /// A pre-install failure may be abandoned explicitly. Conflict and
    /// uncertain outcomes remain blocked and require inspecting the archive.
    @discardableResult func discardFailedFlagWrite(expecting id: UUID) -> Bool {
        guard canResolveFlagFailure, failedFlagIntent?.id == id else { return false }
        failedFlagIntent = nil
        flagsWriteProblem = nil
        writeRevision = UUID()
        return true
    }

    /// Return only a verified flag snapshot. The caller installs it in live
    /// state or the pre-demo snapshot; a failure never publishes the proposal.
    func finishFlagWrite(_ report: TakeFlagWriteReport) -> Set<UUID>? {
        guard let pending = pendingFlagWrite, pending.token == report.token else { return nil }
        pendingFlagWrite = nil
        switch report.result {
        case .saved:
            failedFlagIntent = nil
            flagsWriteProblem = nil
            return pending.intent.flags
        case .conflict(let description):
            flagsProblem = description
            flagsWriteProblem = "The flag change was not saved; the on-screen flags were not updated."
        case .uncertain(let description):
            flagsProblem = description
            flagsWriteProblem = "The flag change could not be confirmed; on-screen flags may differ from the saved file."
        case .cleanupFailed(let description):
            flagsCleanupProblem = description
            flagsWriteProblem = "The flag change was not saved; check the temporary-file warning before retrying or discarding it."
        case .failed(let description):
            flagsWriteProblem = "Could not save the flag change. The on-screen flags were not updated. \(description) Check the problem, then retry or discard the change."
        }
        failedFlagIntent = pending.intent
        // Even if a journal already needed attention, a newly failed flag
        // invalidates an earlier quit override for the aggregate risk.
        writeRevision = UUID()
        return nil
    }

    func installConfirmedFlags(_ flags: Set<UUID>) {
        state.flags = flags
    }

    /// Fail closed if a verified disk update cannot be attached to the live
    /// snapshot. Do not claim that an old on-screen flag represents the file.
    func flagPublicationFailed() {
        confirmedFlagPublicationProblem = true
        flagsProblem = "The take flags were saved, but their live display could not be updated safely. Inspect take-flags.v1.json and reopen FX3 Director."
        writeRevision = UUID()
    }
}
