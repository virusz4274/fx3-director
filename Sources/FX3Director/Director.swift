import StudioCore
import AppKit
import AVFoundation

/// Written with the shot plan, independently of individual take journals.
/// A reservation records an attempted start, not a successful recording.
struct ShotTakeLedger: Codable, Equatable {
    struct Entry: Codable, Equatable {
        let id: UUID
        var includedInAggregate: Bool
    }
    let version: Int
    let generation: UUID
    let legacyCount: Int
    var attempts: [Entry]

    init(legacyCount: Int) {
        version = 1; generation = UUID(); self.legacyCount = legacyCount; attempts = []
    }
}

struct Shot: Codable, Identifiable, Equatable {
    var id = UUID()
    var title: String, line: String, framing: String, light: String, seconds: Int
    var takes = 0, good = false
    var takeLedger: ShotTakeLedger? = nil
    enum CodingKeys: String, CodingKey { case id, title, line, framing, light, seconds, takes, good, takeLedger }
    init(id: UUID = UUID(), title: String, line: String, framing: String, light: String, seconds: Int) {
        self.id = id
        self.title = title; self.line = line; self.framing = framing; self.light = light; self.seconds = seconds
    }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try c.decode(String.self, forKey: .title); line = try c.decode(String.self, forKey: .line)
        framing = try c.decode(String.self, forKey: .framing); light = try c.decode(String.self, forKey: .light)
        seconds = try c.decode(Int.self, forKey: .seconds)
        takes = try c.decodeIfPresent(Int.self, forKey: .takes) ?? 0; good = try c.decodeIfPresent(Bool.self, forKey: .good) ?? false
        takeLedger = try c.decodeIfPresent(ShotTakeLedger.self, forKey: .takeLedger)
    }
    var hasLines: Bool { !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Long enough to actually say the line at a relaxed pace.
    var duration: Double { StudioText.shotDuration(line: line, seconds: seconds) }
}
struct Script: Codable, Equatable {
    var title: String, look: String
    var shots: [Shot]
    var selectedShotID: UUID?
}

/// Editable fields deliberately exclude identity, take counts and done marks.
struct ShotFields: Equatable {
    var title: String, line: String, framing: String, light: String, seconds: Int
    init(title: String, line: String, framing: String, light: String, seconds: Int) {
        self.title = title; self.line = line; self.framing = framing; self.light = light; self.seconds = seconds
    }
    init(_ shot: Shot) {
        self.init(title: shot.title, line: shot.line, framing: shot.framing, light: shot.light, seconds: shot.seconds)
    }
}

enum ShotPlanError: LocalizedError {
    case stale, busy, unreadable, missingShot, invalid(String)
    var errorDescription: String? {
        switch self {
        case .stale: return "The shot plan changed. Review it again before saving."
        case .busy: return "Finish the current take or operation before changing the shot plan."
        case .unreadable: return "The saved shot plan could not be read or changed. Reopen FX3 Director to check it."
        case .missingShot: return "This shot is no longer in the plan."
        case .invalid(let message): return message
        }
    }
}

struct Look: Decodable {
    struct Change: Decodable { var setting: Setting; var value: String; var why: String }
    var note: String, ready: Bool, grade: String, changes: [Change], lights: [ProposedLight], physical: [String]
}
struct Step: Decodable { var say: String, task: String, ready: Bool, grade: String, changes: [Look.Change], lights: [ProposedLight] }
struct DriftAdvice: Decodable { var note: String, physical: [String] }
struct Review: Decodable { var keep: Bool; var note: String; var fixes: [String] }
struct Note: Identifiable { enum Kind { case director, you, change, problem, take }; let id = UUID(); var kind: Kind; var text: String }

@MainActor final class Director: ObservableObject {
    static let maximumScriptBytes = 32 * 1_048_576
    static let maximumLedgerEntries = 20_000
    @Published var brief = ""
    @Published var script: Script? {
        didSet {
            if !restoring {
                preserveBeforeDemo(script: oldValue, index: shotIndex)
                scriptRevision = UUID()
            }
            save()
        }
    }
    @Published var shotIndex = 0 {
        didSet {
            if oldValue != shotIndex {
                if !restoring {
                    preserveBeforeDemo(script: script, index: oldValue)
                    scriptRevision = UUID()
                }
                save()
            }
        }
    }
    /// Changes even when an edit or selection is subsequently changed back.
    @Published private(set) var scriptRevision = UUID()
    @Published private(set) var scriptProblem: String?
    private var scriptCleanupProblem: String?
    private(set) var scriptUnreadable = false
    private var savedShotID: UUID?
    @Published private(set) var shotHistory: [ShotAttempt] = []
    @Published private(set) var historyProblem: String?
    @Published var notes: [Note] = []
    @Published var takeFeedback: (note: Note, route: RecordingRoute)?
    @Published var busy: String?
    @Published var countdown: Int?
    @Published var speak = true { didSet { if canSavePreferences { defaults.set(speak, forKey: "speakNotes") } } }
    private let liveAdvisor: StudioAdvisor
    private let demoAdvisor = StudioAdvisor(offline: true)
    var advisor: StudioAdvisor { camera.demo && persists ? demoAdvisor : liveAdvisor }
    let lighting: StudioLighting
    let sceneLibrary: SceneLibrary
    @Published var sceneRecovery: SceneRecovery?
    let camera: Camera, frames: FrameStore, amaran: Amaran, obs: OBS, sets: Sets, cleaner: CleanQueue
    /// The journal itself belongs exclusively to the history writer after init.
    let journalDirectory: URL
    let historyStore: ShotHistoryStore
    private let defaults: UserDefaults
    private let scriptFile: StudioStorage.ArchiveFile
    #if DEBUG
    /// Inject archive faults in disconnected tests without changing autosave.
    var scriptCompareAndSaveTestHook: ((StudioStorage.ArchiveFile.WriteStage) throws -> Void)? {
        get { scriptFile.compareAndSaveTestHook }
        set { scriptFile.compareAndSaveTestHook = newValue }
    }
    #endif
    private var restoring = false
    private struct DemoPlanState {
        var script: Script?
        let index: Int
        var history: ShotHistoryStore.State
    }
    private var demoPlanState: DemoPlanState?
    /// A late callback from a demo take must not be journaled as a real take
    /// if the camera leaves demo before that callback arrives.
    var demoAttemptIDs = Set<UUID>()
    enum AttemptOrigin: Equatable { case live, simulated }
    private var attemptOrigins: [UUID: AttemptOrigin] = [:]
    private var demoAttemptSessions: [UUID: UUID] = [:]
    private var canSavePreferences: Bool { persists && !camera.demo && !restoring }
    var manualTake: TakeCoordinator?
    /// Any marked section pauses the old manual-file reader clock. Only a
    /// section for the parent's shot suppresses its additional take count.
    var manualTakeWithMarkers: UUID?
    var manualTakeWithSameShotMarkers: UUID?
    var runningTake: TakeCoordinator?
    var takeMonitor: Task<Void, Never>?
    var observedCameraTake = ObservedTakeTracker()
    var observedOBSTake = ObservedTakeTracker()
    var observationMonitor: Task<Void, Never>?
    /// Reader state only; it must not affect OBS ownership or take counting.
    @Published var suppressedManualOBSClock: UUID?
    @Published var recorderBusy = false
    /// When the current take began, for the prompter. OBS keeps rolling between takes.
    @Published var takeSince: Date?
    private var reference: FrameStats?, drift = 0, lastAdvice = Date.distantPast
    var isRecording: Bool { camera.recording || obs.active }
    private var gradeKey: String { "grade" + camera.source.preferenceSuffix }
    private var adjustKey: String { "adjust" + camera.source.preferenceSuffix }
    @Published private var protectedColourKeys = Set<String>()
    var colourProblem: String? {
        guard !protectedColourKeys.isEmpty, !camera.demo else { return nil }
        let fields = protectedColourKeys.count == 2 ? "look and correction" :
            protectedColourKeys.contains(gradeKey) ? "look" : "correction"
        return "Couldn’t load the saved \(fields) for \(camera.source.rawValue). Changes to the \(fields) are temporary."
    }

    private func loadColour() {
        let grade = defaults.string(forKey: gradeKey).flatMap(Grade.init(rawValue:))
        let adjust = defaults.data(forKey: adjustKey).flatMap { try? JSONDecoder().decode(Adjust.self, from: $0) }
        var invalid = Set<String>()
        if grade == nil && defaults.object(forKey: gradeKey) != nil { invalid.insert(gradeKey) }
        if adjust == nil && defaults.object(forKey: adjustKey) != nil { invalid.insert(adjustKey) }
        protectedColourKeys = invalid
        frames.grade = grade ?? .off
        frames.adjust = adjust ?? .none
    }

    /// Explicit recovery affects only this source and never calls the hardware or OBS.
    func replaceUnreadableColour(for source: CameraSource) {
        guard source == camera.source, canSavePreferences, !editsLocked, busy == nil,
              frames.adjust.valid, let data = try? JSONEncoder().encode(frames.adjust) else { return }
        if protectedColourKeys.contains(gradeKey) { defaults.set(frames.grade.rawValue, forKey: gradeKey) }
        if protectedColourKeys.contains(adjustKey) { defaults.set(data, forKey: adjustKey) }
        protectedColourKeys.removeAll()
    }

    @Published var preferOBS = false
    var targetsOBS: Bool {
        if camera.demo && persists { return false }
        return preferOBS || camera.prefersOBS && obs.isReady
    }
    var recordsInOBS: Bool { targetsOBS && obs.isReady }
    var uncertain: Bool { camera.recordingUnknown || obs.recordingUnknown }
    var editsLocked: Bool { isRecording || uncertain || countdown != nil || recorderBusy || camera.busy || obs.commandInFlight }
    /// Joining tracks a local section of an already-confirmed OBS recording;
    /// it does not add a marker to OBS, change destination or start a recorder.
    var canJoinOBSSection: Bool {
        !recorderBusy && !uncertain && !camera.busy && !camera.recording && !obs.commandInFlight &&
            obs.isReady && obs.recording && obs.recordingSince != nil && !obs.streaming &&
            !(camera.demo && persists)
    }
    var canStartTake: Bool {
        guard !recorderBusy, !uncertain, !camera.busy, !camera.recording, !obs.commandInFlight else { return false }
        // Never reinterpret an unconfirmed rolling OBS as an idle recorder.
        if obs.recording { return canJoinOBSSection }
        return targetsOBS ? obs.isReady && !obs.streaming : (camera.canRecord && !obs.active)
    }

    func select(_ source: CameraSource, hdmi: HDMI, demo: Bool = false, connect: Bool = true) {
        guard busy == nil, !editsLocked else { return }
        hdmi.stop()
        sending?.cancel()
        reference = nil
        drift = 0
        preferOBS = false
        start("Selecting camera") { [self] in
            let previous = camera.source, wasDemo = camera.demo
            await camera.select(source, demo: demo, connect: connect)
            if persists && (previous != camera.source || (wasDemo && !camera.demo)) { loadColour() }
            if persists && wasDemo && !camera.demo {
                restoring = true
                loadDirectionPreferences()
                cleaner.restorePreference()
                sets.restorePreference()
                restoring = false
                if demoPlanState != nil { restoreAfterDemo() }
                else { shotIndex = script?.shots.firstIndex { $0.id == savedShotID } ?? 0 }
                suppressedManualOBSClock = nil
            }
            if camera.prefersOBS && obs.isReady { preferOBS = true }
            if obs.isReady && !camera.demo { try await obs.use(frames.grade, frames.adjust, colour: outputColour) }
        }
    }
    enum JobKind { case ordinary, obsStream }
    var task: Task<Void, Never>?
    private(set) var jobKind: JobKind = .ordinary
    /// The current Director job has entered recorder arming and may still own
    /// its take or cleanup. Preparing work has not sent a recorder command;
    /// `arm` checks cancellation before it can do so.
    var taskMayOwnRecorder = false
    /// A stream confirmation is independent of a camera recording. Do not
    /// cancel it merely because the operator stops the camera or phone.
    var hasIndependentStreamJob: Bool { busy != nil && jobKind == .obsStream && !taskMayOwnRecorder }
    let voice = Voice()
    let listener = Listener()
    private var openingListener: Task<Void, Never>?
    @Published private(set) var prompting = false

    // Keep the user's listening preference, but never route a reading or mic test
    // through the Director command parser, even inside its follow-up window.
    func setPrompting(_ enabled: Bool, resume: Bool = true) {
        guard prompting != enabled else { return }
        prompting = enabled
        followUntil = .distantPast
        if !resume { listening = false }
        else { refreshListener() }
    }

    private func refreshListener() {
        let previous = openingListener
        previous?.cancel()
        guard listening, !prompting else { listener.close(); return }
        // A cancelled attempt may still be waiting for macOS permission or capture startup.
        openingListener = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled, let self, listening, !prompting else { return }
            await listener.open()
        }
    }

    /// Listening requires an explicit action each session.
    @Published var listening = false {
        didSet { refreshListener() }
    }
    private var thinking: Task<Step, Error>?, later: String?, followUntil = Date.distantPast
    /// What the person has been asked to do, shown large on the picture.
    @Published var ask: String?
    @Published var directing = false
    private var reply: String?
    private func loadDirectionPreferences() {
        speak = defaults.object(forKey: "speakNotes") as? Bool ?? true
    }

    init(camera: Camera, frames: FrameStore, amaran: Amaran? = nil, advisor: StudioAdvisor? = nil, obs: OBS? = nil,
         defaults: UserDefaults = .standard, directory: URL = StudioStorage.directory,
         journalQueueLimit: Int = TakeJournalWriter.defaultLimit,
         journalTestHook: ((TakeJournal.WriteStage) throws -> Void)? = nil,
         flagTestHook: ((StudioStorage.ArchiveFile.WriteStage) throws -> Void)? = nil) {
        let offline = StudioStorage.offline || camera.simulatedOnly
        self.defaults = defaults
        scriptFile = StudioStorage.ArchiveFile(directory.appendingPathComponent("script.json"),
                                               maximumBytes: Self.maximumScriptBytes)
        let takeJournal = TakeJournal(directory: directory)
        journalDirectory = takeJournal.directory
        historyStore = ShotHistoryStore(directory: directory, journal: takeJournal, enabled: !offline,
                                        queueLimit: journalQueueLimit, testHook: journalTestHook,
                                        flagTestHook: flagTestHook)
        cleaner = CleanQueue(defaults: offline ? nil : defaults)
        self.liveAdvisor = advisor ?? StudioAdvisor(offline: offline, defaults: defaults)
        sets = Sets(directory: directory, enabled: !offline, defaults: defaults)
        sceneLibrary = SceneLibrary(directory: directory, enabled: !offline)
        self.camera = camera; self.frames = frames; self.amaran = amaran ?? Amaran()
        self.obs = obs ?? OBS()
        lighting = StudioLighting(amaran: self.amaran, demo: offline, defaults: defaults)
        lighting.profileBusy = { [weak self] in self?.busy != nil || self?.takeSince != nil }
        lighting.isLocked = { [weak self] in
            guard let self else { return true }
            return editsLocked || (camera.demo && !lighting.demo)
        }
        listener.onHeard = { [weak self] t in self?.heard(t) }
        listener.onProblem = { [weak self] t in self?.say(.problem, t) }
        // Two words, so a cough doesn't cut the director off.
        listener.onPartial = { [weak self] t in
            guard let self, voice.isSpeaking, t.split(separator: " ").count >= 2, directing || Self.called(t) != nil || Date() < followUntil else { return }
            voice.stop()
        }
        listener.deaf = { [weak self] in
            guard let self else { return true }
            // Through a speaker, the microphone hears the director too. In headphones it doesn't, so they can talk over each other.
            return prompting || editsLocked || takeSince != nil ||
                countdown != nil || (voice.isSpeaking && !Voice.onHeadphones)
        }
        cleaner.busyRecording = { [weak self] in self?.isRecording ?? false }
        cleaner.canSavePreference = { [weak self] in self?.canSavePreferences == true }
        sets.canSavePreference = { [weak self] in self?.canSavePreferences == true }
        cleaner.report = { [weak self] ok, t in self?.say(ok ? .change : .problem, t) }
        self.obs.onLost = { [weak self] t in self?.say(.problem, t) }
        historyStore.onWrite = { [weak self] report in self?.finishedTakeJournalWrite(report) }
        historyStore.onFlagWrite = { [weak self] report in self?.finishedTakeFlagWrite(report) }
        publishShotHistory()
        startObservedTakeMonitor()
        guard !offline else { return }
        // Loading must not trigger autosave, even if a file is unreadable.
        defer { persists = true }
        loadDirectionPreferences()
        loadColour()
        if let raw = defaults.string(forKey: "studio.outputFormat"), let format = Format(rawValue: raw) {
            self.obs.format = format
        }
        do {
            guard let stored = try scriptFile.load(Script.self) else { return }
            guard Set(stored.shots.map(\.id)).count == stored.shots.count,
                  stored.shots.allSatisfy({ $0.takes >= 0 && $0.takes < Int.max }) else {
                throw CameraError("Invalid saved shot progress.")
            }
            try Self.validateLedgers(stored)
            script = stored
            if let id = stored.selectedShotID { shotIndex = stored.shots.firstIndex { $0.id == id } ?? 0 }
            savedShotID = shot?.id
        } catch {
            scriptUnreadable = true
            scriptProblem = "Couldn’t open script.json. The file is unchanged. Check it in Application Support before saving a new script."
        }
    }
    var persists = false
    private func withScriptCleanupWarning(_ message: String?) -> String? {
        guard let warning = scriptCleanupProblem else { return message }
        guard let message, message != warning else { return warning }
        return message + " " + warning
    }

    func save() {
        // A driver can leave demo without going through Director.select. Drop
        // its temporary state before any later direct-property autosave.
        if restoreDemoIfNeeded() { return }
        guard canSavePreferences, !scriptUnreadable, var copy = script else { return }
        copy.selectedShotID = shot?.id
        do {
            try Self.validateLedgers(copy)
            try scriptFile.save(copy)
            savedShotID = copy.selectedShotID
            scriptProblem = scriptCleanupProblem
        } catch let uncertain as StudioStorage.ArchiveFile.WriteMayHaveChanged {
            scriptUnreadable = true
            scriptProblem = withScriptCleanupWarning(uncertain.localizedDescription)
            say(.problem, uncertain.localizedDescription)
        } catch let cleanup as StudioStorage.ArchiveFile.CandidateCleanupFailed {
            scriptCleanupProblem = cleanup.localizedDescription
            scriptProblem = scriptCleanupProblem
            say(.problem, cleanup.localizedDescription)
        } catch let conflict as StudioStorage.Conflict {
            scriptUnreadable = true
            scriptProblem = withScriptCleanupWarning(conflict.localizedDescription)
            say(.problem, conflict.localizedDescription)
        } catch {
            let message = "Couldn’t save the script, selected shot and take counts. Check disk space and permissions."
            scriptProblem = withScriptCleanupWarning(message)
            say(.problem, message)
        }
    }

    var shot: Shot? { script.flatMap { $0.shots.indices.contains(shotIndex) ? $0.shots[shotIndex] : nil } }

    // MARK: Local checklist and reviewed plans

    /// In-app camera demo begins with the real plan in memory. Keep a separate
    /// snapshot before the first demo mutation so none of its temporary plan,
    /// progress, history or flags can later be saved as live studio data.
    func preserveBeforeDemo(script previous: Script?, index: Int) {
        guard persists, camera.demo, !restoring, demoPlanState == nil else { return }
        demoPlanState = DemoPlanState(script: previous, index: index, history: historyStore.snapshot())
    }

    func preserveBeforeDemo() { preserveBeforeDemo(script: script, index: shotIndex) }

    @discardableResult func restoreDemoIfNeeded() -> Bool {
        guard persists, !camera.demo, !restoring, demoPlanState != nil else { return false }
        restoreAfterDemo()
        return true
    }

    private func restoreAfterDemo() {
        guard let saved = demoPlanState else { return }
        demoPlanState = nil
        restoring = true
        script = saved.script
        shotIndex = saved.index
        historyStore.restore(saved.history)
        publishShotHistory()
        restoring = false
        scriptRevision = UUID()
    }

    func publishShotHistory() {
        shotHistory = historyStore.attempts
        historyProblem = historyStore.problem
    }

    /// Capture this once when the coordinator is created, not when a delayed
    /// callback happens to arrive after a camera-mode change.
    func captureAttemptOrigin(_ record: TakeRecord) {
        guard attemptOrigins[record.id] == nil else { return }
        let origin: AttemptOrigin = !persists || camera.demo ? .simulated : .live
        attemptOrigins[record.id] = origin
        if origin == .simulated && persists {
            demoAttemptIDs.insert(record.id)
            demoAttemptSessions[record.id] = camera.sessionID
        }
    }

    func attemptOrigin(_ record: TakeRecord) -> AttemptOrigin {
        // Compatibility for records produced outside Director (including old
        // journals and synthetic coordinators). Production captures at creation.
        if let origin = attemptOrigins[record.id] { return origin }
        captureAttemptOrigin(record)
        return attemptOrigins[record.id]!
    }

    /// A simulated callback from an earlier demo must not enter a later demo
    /// session, even if both callbacks observe `camera.demo == true`.
    func acceptsAttemptCallback(_ record: TakeRecord) -> Bool {
        guard persists && attemptOrigin(record) == .simulated else { return true }
        return camera.demo && demoAttemptSessions[record.id] == camera.sessionID
    }

    func recordLiveAttemptDuringDemo(_ record: TakeRecord) {
        preserveBeforeDemo()
        guard var saved = demoPlanState else { return }
        historyStore.record(record, persist: true)
        historyStore.copyRecord(record.id, into: &saved.history)
        demoPlanState = saved
        publishShotHistory()
    }

    /// A live write can finish after entering demo. Update only its write
    /// status in the saved live snapshot; never replace a newer record, flag,
    /// or the temporary demo state with an old asynchronous acknowledgement.
    private func finishedTakeJournalWrite(_ report: TakeJournalWriteReport) {
        restoreDemoIfNeeded()
        let previous = historyProblem
        historyStore.apply(report)
        if persists && camera.demo {
            preserveBeforeDemo()
            if var saved = demoPlanState {
                historyStore.apply(report, into: &saved.history)
                let retried = historyStore.retryDirtyWrites(into: &saved.history)
                for id in Set(retried + [report.id]) {
                    historyStore.copyWriteStatus(id, from: saved.history)
                }
                demoPlanState = saved
            }
        } else {
            historyStore.retryDirtyWrites()
        }
        publishShotHistory()
        announceHistoryProblem(after: previous)
    }

    /// The live flag archive can finish while camera demo is showing temporary
    /// flags. Publish its verified snapshot only into the saved live state.
    private func finishedTakeFlagWrite(_ report: TakeFlagWriteReport) {
        restoreDemoIfNeeded()
        if persists && camera.demo { preserveBeforeDemo() }
        if let flags = historyStore.finishFlagWrite(report) {
            if persists && camera.demo {
                if var saved = demoPlanState {
                    saved.history.flags = flags
                    demoPlanState = saved
                } else {
                    historyStore.flagPublicationFailed()
                }
            } else {
                historyStore.installConfirmedFlags(flags)
            }
        }
        publishShotHistory()
    }

    var hasFailedTakeLogsToRetry: Bool { historyStore.canRetryFailedWrites }
    var canRetryFailedTakeLogs: Bool { persists && !camera.demo && hasFailedTakeLogsToRetry }

    var failedFlagChangeID: UUID? { historyStore.failedFlagChangeID }
    var failedFlagChangeDescription: String? { historyStore.failedFlagChangeDescription }
    var hasRecoverableFlagFailure: Bool { historyStore.hasRecoverableFlagFailure }
    var canResolveFlagFailure: Bool {
        persists && !camera.demo && canChangeShot && historyStore.canResolveFlagFailure
    }
    /// Discarding a known pre-install failure changes no archive or recorder,
    /// so it remains available even if the shot plan cannot be edited.
    var canDiscardFlagFailure: Bool {
        persists && !camera.demo && historyStore.canResolveFlagFailure
    }

    @discardableResult func retryFailedFlagWrite(expecting id: UUID) -> Bool {
        guard !restoreDemoIfNeeded(), canResolveFlagFailure,
              historyStore.retryFailedFlagWrite(expecting: id) else { return false }
        publishShotHistory()
        return true
    }

    @discardableResult func discardFailedFlagWrite(expecting id: UUID) -> Bool {
        guard !restoreDemoIfNeeded(), canDiscardFlagFailure,
              historyStore.discardFailedFlagWrite(expecting: id) else { return false }
        publishShotHistory()
        return true
    }

    /// This only enqueues live snapshots; demo state must never be submitted
    /// to the live journal. Recorder commands do not wait for the retry.
    @discardableResult func retryFailedTakeLogs() -> Int {
        restoreDemoIfNeeded()
        guard canRetryFailedTakeLogs else { return 0 }
        let previous = historyProblem
        let attempted = historyStore.retryFailedWrites()
        if attempted > 0 {
            // Only write status changed; avoid sorting the full history here.
            historyProblem = historyStore.problem
            announceHistoryProblem(after: previous)
        }
        return attempted
    }

    /// Progress can change between confirmed OBS sections without stopping
    /// the enclosing recording. An active card take or a transition still wins.
    var canChangeShot: Bool {
        guard !scriptUnreadable, busy == nil, countdown == nil, runningTake == nil,
              !recorderBusy, !camera.busy, !camera.recording, !uncertain, !obs.commandInFlight else { return false }
        if let manualTake {
            guard manualTake.record.destination == .obs, obs.recording else { return false }
        }
        if obs.active { return obs.isReady && obs.recording && obs.recordingSince != nil }
        return true
    }

    var canEditShotPlan: Bool {
        busy == nil && !editsLocked && runningTake == nil && manualTake == nil && !scriptUnreadable
    }

    var canFlagTakes: Bool { !persists || camera.demo || historyStore.canSaveFlags }

    func attempts(for shotID: UUID) -> [ShotAttempt] { shotHistory.filter { $0.record.shotID == shotID } }

    /// Reservations are evidence of an attempted start, not invented journal
    /// entries or confirmed outcomes. A missing individual log stays missing.
    func reservedUnloggedAttemptCount(for shotID: UUID) -> Int {
        guard let ledger = script?.shots.first(where: { $0.id == shotID })?.takeLedger else { return 0 }
        let visible = Set(attempts(for: shotID).filter { $0.record.shotLedgerID == ledger.generation }.map(\.id))
        return ledger.attempts.filter { !visible.contains($0.id) }.count
    }

    /// Legacy scripts stored only an aggregate count. A count without a
    /// corresponding completed journal is not an invented take outcome. New
    /// reservations cannot be subtracted from that frozen legacy baseline.
    func legacyUnloggedTakeCount(for shotID: UUID) -> Int {
        guard let shot = script?.shots.first(where: { $0.id == shotID }) else { return 0 }
        let ledger = shot.takeLedger
        let knownCompleted = attempts(for: shotID).filter {
            $0.countsAsAttempt && $0.record.observedExternally != true &&
                ($0.record.outcome == .stopped || $0.record.outcome == .marked) &&
                (ledger == nil || $0.record.shotLedgerID != ledger?.generation)
        }.count
        return max(0, (ledger?.legacyCount ?? shot.takes) - knownCompleted)
    }

    func takeCount(for shotID: UUID) -> Int {
        let recorded = attempts(for: shotID).filter(\.countsAsAttempt).count
        let (withLegacy, legacyOverflow) = recorded.addingReportingOverflow(legacyUnloggedTakeCount(for: shotID))
        guard !legacyOverflow else { return Int.max }
        let (count, reservedOverflow) = withLegacy.addingReportingOverflow(reservedUnloggedAttemptCount(for: shotID))
        return reservedOverflow ? Int.max : count
    }

    /// Preserve the numeric projection for existing callers, but don't present
    /// it as exact when old unlinked OBS evidence might include the same take.
    func legacyOBSCountIsUncertain(for shotID: UUID) -> Bool {
        ShotHistoryAmbiguity.legacyOBSCountIsUncertain(for: shotID, in: shotHistory, demoAttemptIDs: demoAttemptIDs)
    }

    /// Old aggregates have no saved mapping to their journals. A reservation
    /// without its matching log, or a stale completion log, is also uncertain.
    func takeCountIsUncertain(for shotID: UUID) -> Bool {
        guard let shot = script?.shots.first(where: { $0.id == shotID }) else { return false }
        if scriptUnreadable || historyStore.recordsIncomplete || legacyOBSCountIsUncertain(for: shotID) { return true }
        let records = attempts(for: shotID), ledger = shot.takeLedger
        // Polling and reconnects cannot prove that every external recording
        // was observed once, or that another window did not log it too.
        if records.contains(where: { $0.record.observedExternally == true }) { return true }
        let legacy = ledger?.legacyCount ?? shot.takes
        if legacy > 0 && records.contains(where: { attempt in
            guard attempt.countsAsAttempt, ledger == nil || attempt.record.shotLedgerID != ledger?.generation else { return false }
            switch attempt.record.outcome {
            case .stopped, .marked, .starting, .recording, .unknown: return true
            case .cancelled, .interrupted: return false
            }
        }) { return true }
        guard let ledger else { return false }
        let byID = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
        let ids = Set(ledger.attempts.map(\.id))
        if records.contains(where: { $0.record.shotLedgerID == ledger.generation && !ids.contains($0.id) }) { return true }
        return ledger.attempts.contains { entry in
            guard let record = byID[entry.id]?.record, record.shotLedgerID == ledger.generation else { return true }
            let unfinished = record.outcome == .starting || record.outcome == .recording || record.outcome == .unknown
            return (entry.includedInAggregate && record.outcome != .stopped && record.outcome != .marked) ||
                (record.parentTakeID != nil && unfinished)
        }
    }

    func setTakeFlag(_ flagged: Bool, takeID: UUID) throws {
        restoreDemoIfNeeded()
        preserveBeforeDemo()
        do {
            try historyStore.setFlag(flagged, takeID: takeID, persist: persists && !camera.demo)
            publishShotHistory()
        } catch {
            publishShotHistory()
            throw error
        }
    }

    private enum PlanChange { case structure, checklist, recorder }

    private func requirePlanChange(_ kind: PlanChange, revision: UUID, allowedBusy: String?) throws {
        restoreDemoIfNeeded()
        guard revision == scriptRevision else { throw ShotPlanError.stale }
        guard !scriptUnreadable else { throw ShotPlanError.unreadable }
        switch kind {
        case .structure:
            guard !editsLocked, runningTake == nil, manualTake == nil,
                  busy == nil || (allowedBusy != nil && busy == allowedBusy) else { throw ShotPlanError.busy }
        case .checklist:
            guard canChangeShot else { throw ShotPlanError.busy }
        case .recorder:
            // A finishing owned take records its count even while the job is
            // busy or OBS remains rolling. This never starts or stops anything.
            break
        }
        if case .recorder = kind {} else { try Task.checkCancellation() }
    }

    private static func validateLedgers(_ candidate: Script) throws {
        var remaining = maximumLedgerEntries
        var allIDs = Set<UUID>()
        for shot in candidate.shots {
            guard let ledger = shot.takeLedger else { continue }
            guard ledger.version == 1, ledger.legacyCount >= 0, ledger.attempts.count <= remaining else {
                throw ShotPlanError.invalid("The saved attempt ledger is invalid or too large.")
            }
            remaining -= ledger.attempts.count
            for entry in ledger.attempts {
                guard allIDs.insert(entry.id).inserted else {
                    throw ShotPlanError.invalid("The saved attempt ledger has duplicate identities.")
                }
            }
            let completed = ledger.attempts.filter(\.includedInAggregate).count
            let (expected, overflow) = ledger.legacyCount.addingReportingOverflow(completed)
            guard !overflow, expected == shot.takes, expected < Int.max else {
                throw ShotPlanError.invalid("The saved take total does not match its ledger.")
            }
        }
    }

    private static func validateIdentity(_ candidate: Script) throws {
        let ids = Set(candidate.shots.map(\.id))
        guard ids.count == candidate.shots.count,
              candidate.shots.allSatisfy({ $0.takes >= 0 && $0.takes < Int.max }),
              candidate.selectedShotID.map({ ids.contains($0) }) ?? true else {
            throw ShotPlanError.invalid("The shot plan has invalid identities or progress.")
        }
        try validateLedgers(candidate)
    }

    private static func validateMetadata(title: String, look: String) throws {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              title.count <= 250, look.count <= 2000 else {
            throw ShotPlanError.invalid("Give the plan a title of 1–250 characters and keep its look under 2001 characters.")
        }
    }

    private static func validateFields(_ fields: ShotFields) throws {
        guard !fields.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              fields.title.count <= 250, fields.line.count <= 5000,
              fields.framing.count <= 1000, fields.light.count <= 1000,
              (1...600).contains(fields.seconds) else {
            throw ShotPlanError.invalid("Check the shot: title 1–250 characters, line up to 5000, cues up to 1000, and duration 1–600 seconds.")
        }
        guard StudioText.shotDuration(line: fields.line, seconds: fields.seconds) <= 600 else {
            throw ShotPlanError.invalid("The shot and its spoken line must fit within 600 seconds.")
        }
    }

    /// Older saved shots may exceed today's drafting bounds. Validate only
    /// fields the operator changes, so fixing one field never discards or
    /// prevents preserving a different, untouched legacy field.
    private static func validateEditedFields(_ fields: ShotFields, previous: Shot) throws {
        if fields.title != previous.title {
            guard !fields.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, fields.title.count <= 250 else {
                throw ShotPlanError.invalid("Give the shot a title of 1–250 characters.")
            }
        }
        if fields.line != previous.line, fields.line.count > 5000 {
            throw ShotPlanError.invalid("Keep the shot line under 5001 characters.")
        }
        if fields.framing != previous.framing, fields.framing.count > 1000 {
            throw ShotPlanError.invalid("Keep the framing cue under 1001 characters.")
        }
        if fields.light != previous.light, fields.light.count > 1000 {
            throw ShotPlanError.invalid("Keep the light cue under 1001 characters.")
        }
        if fields.seconds != previous.seconds, !(1...600).contains(fields.seconds) {
            throw ShotPlanError.invalid("Choose a shot duration from 1–600 seconds.")
        }
        if fields.seconds != previous.seconds || fields.line != previous.line {
            guard StudioText.shotDuration(line: fields.line, seconds: fields.seconds) <= 600 else {
                throw ShotPlanError.invalid("The shot and its spoken line must fit within 600 seconds.")
            }
        }
    }

    private static func validateReviewed(_ candidate: Script) throws {
        try validateIdentity(candidate)
        try validateMetadata(title: candidate.title, look: candidate.look)
        guard candidate.shots.count <= 50 else { throw ShotPlanError.invalid("A plan can have at most 50 shots.") }
        for shot in candidate.shots { try validateFields(ShotFields(shot)) }
        guard candidate.shots.reduce(0, { $0 + $1.duration }) <= 3600 else {
            throw ShotPlanError.invalid("The plan must fit within 3600 seconds.")
        }
    }

    /// Performs validation and an expected-byte-checked save before publishing
    /// either the plan or selected shot. The final callback is synchronous and
    /// must only recheck request validity; it must not mutate the Director.
    private func commitScript(_ candidate: Script, expecting revision: UUID, change: PlanChange,
                              allowedBusy: String? = nil, beforeCommit: () throws -> Void = {}) throws {
        try requirePlanChange(change, revision: revision, allowedBusy: allowedBusy)
        try Self.validateIdentity(candidate)
        let persistent = canSavePreferences
        let selected = candidate.selectedShotID.flatMap { id in candidate.shots.firstIndex { $0.id == id } } ?? 0
        if persistent {
            var callbackFailed = false
            do {
                try scriptFile.compareAndSave(candidate) {
                    do {
                        try beforeCommit()
                        try self.requirePlanChange(change, revision: revision, allowedBusy: allowedBusy)
                        guard self.canSavePreferences else { throw ShotPlanError.stale }
                    } catch {
                        callbackFailed = true
                        throw error
                    }
                }
            } catch {
                if let uncertain = error as? StudioStorage.ArchiveFile.WriteMayHaveChanged {
                    scriptUnreadable = true
                    scriptProblem = withScriptCleanupWarning(uncertain.localizedDescription)
                } else if let cleanup = error as? StudioStorage.ArchiveFile.CandidateCleanupFailed {
                    // Cleanup can fail after the caller's final validation
                    // failed; surface its guidance even in that case.
                    scriptCleanupProblem = cleanup.localizedDescription
                    scriptProblem = scriptCleanupProblem
                } else if !callbackFailed {
                    if let conflict = error as? StudioStorage.Conflict {
                        scriptUnreadable = true
                        scriptProblem = withScriptCleanupWarning(conflict.localizedDescription)
                    } else {
                        scriptProblem = withScriptCleanupWarning("Couldn’t save the shot plan. Check disk space and permissions.")
                    }
                }
                throw error
            }
        } else {
            try beforeCommit()
            try requirePlanChange(change, revision: revision, allowedBusy: allowedBusy)
            guard !canSavePreferences else { throw ShotPlanError.stale }
        }
        preserveBeforeDemo()
        restoring = true
        script = candidate
        shotIndex = selected
        restoring = false
        scriptRevision = UUID()
        if persistent {
            savedShotID = shot?.id
            scriptProblem = scriptCleanupProblem
        }
    }

    /// The revision is captured at review/staging time, not at approval time.
    /// `beforeCommit` is the last synchronous cancellation/disconnect check;
    /// cancellation after the atomic replacement cannot undo a saved plan.
    func replaceReviewedScript(_ replacement: Script, expecting revision: UUID,
                               beforeCommit: () throws -> Void = {}) throws {
        try Self.validateReviewed(replacement)
        try commitScript(replacement, expecting: revision, change: .structure, beforeCommit: beforeCommit)
    }

    func createEmptyScript(title: String, look: String, expecting revision: UUID) throws {
        guard script == nil else { throw ShotPlanError.stale }
        try Self.validateMetadata(title: title, look: look)
        try commitScript(Script(title: title, look: look, shots: [], selectedShotID: nil),
                         expecting: revision, change: .structure)
    }

    @discardableResult func addShot(_ fields: ShotFields, expecting revision: UUID) throws -> UUID {
        try Self.validateFields(fields)
        var updated = script ?? Script(title: "New plan", look: "", shots: [], selectedShotID: nil)
        guard updated.shots.count < 50 else { throw ShotPlanError.invalid("A plan can have at most 50 shots.") }
        let added = Shot(title: fields.title, line: fields.line, framing: fields.framing,
                         light: fields.light, seconds: fields.seconds)
        updated.shots.append(added)
        guard updated.shots.reduce(0, { $0 + $1.duration }) <= 3600 else {
            throw ShotPlanError.invalid("The plan must fit within 3600 seconds.")
        }
        updated.selectedShotID = added.id
        try commitScript(updated, expecting: revision, change: .structure)
        return added.id
    }

    func editShot(id: UUID, fields: ShotFields, expecting revision: UUID) throws {
        guard var updated = script, let index = updated.shots.firstIndex(where: { $0.id == id }) else {
            throw ShotPlanError.missingShot
        }
        try Self.validateEditedFields(fields, previous: updated.shots[index])
        let previousDuration = updated.shots.reduce(0, { $0 + $1.duration })
        updated.shots[index].title = fields.title
        updated.shots[index].line = fields.line
        updated.shots[index].framing = fields.framing
        updated.shots[index].light = fields.light
        updated.shots[index].seconds = fields.seconds
        let nextDuration = updated.shots.reduce(0, { $0 + $1.duration })
        guard nextDuration <= 3600 || nextDuration <= previousDuration else {
            throw ShotPlanError.invalid("The plan must fit within 3600 seconds.")
        }
        updated.selectedShotID = shot?.id
        try commitScript(updated, expecting: revision, change: .structure)
    }

    func editScript(title: String, look: String, expecting revision: UUID) throws {
        guard var updated = script else { throw ShotPlanError.stale }
        if title != updated.title {
            guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, title.count <= 250 else {
                throw ShotPlanError.invalid("Give the plan a title of 1–250 characters.")
            }
        }
        if look != updated.look, look.count > 2000 {
            throw ShotPlanError.invalid("Keep the look under 2001 characters.")
        }
        updated.title = title
        updated.look = look
        updated.selectedShotID = shot?.id
        try commitScript(updated, expecting: revision, change: .structure)
    }

    private func suppressOldManualOBSClock() {
        guard let manualTake, manualTake.record.destination == .obs, obs.isReady, obs.recording else { return }
        suppressedManualOBSClock = manualTake.record.id
    }

    func selectShot(id: UUID) throws {
        let revision = scriptRevision
        try requirePlanChange(.checklist, revision: revision, allowedBusy: nil)
        guard var updated = script, updated.shots.contains(where: { $0.id == id }) else { throw ShotPlanError.missingShot }
        guard shot?.id != id else { return }
        updated.selectedShotID = id
        try commitScript(updated, expecting: revision, change: .checklist)
        suppressOldManualOBSClock()
    }

    func setShotDone(_ done: Bool, shotID: UUID) throws {
        let revision = scriptRevision
        try requirePlanChange(.checklist, revision: revision, allowedBusy: nil)
        guard var updated = script, let index = updated.shots.firstIndex(where: { $0.id == shotID }) else {
            throw ShotPlanError.missingShot
        }
        guard updated.shots[index].good != done else { return }
        updated.shots[index].good = done
        updated.selectedShotID = shot?.id
        try commitScript(updated, expecting: revision, change: .checklist)
    }

    func doneAndNext() throws {
        guard let id = shot?.id else { throw ShotPlanError.missingShot }
        try doneAndNext(expectedShotID: id, expecting: scriptRevision)
    }

    /// The UI captures both values when constructing the action. A queued or
    /// repeated click must not complete the shot selected by an earlier click.
    func doneAndNext(expectedShotID id: UUID, expecting revision: UUID) throws {
        try requirePlanChange(.checklist, revision: revision, allowedBusy: nil)
        guard shot?.id == id else { throw ShotPlanError.stale }
        guard var updated = script, updated.shots.indices.contains(shotIndex) else { throw ShotPlanError.missingShot }
        updated.shots[shotIndex].good = true
        let next = min(shotIndex + 1, updated.shots.count - 1)
        updated.selectedShotID = updated.shots[next].id
        try commitScript(updated, expecting: revision, change: .checklist)
        suppressOldManualOBSClock()
    }

    /// The UI resets only its linked shot reader after this succeeds. A
    /// retake does not change the done mark or command a recorder.
    func retakeShot() throws {
        guard let id = shot?.id else { throw ShotPlanError.missingShot }
        try retakeShot(expectedShotID: id, expecting: scriptRevision)
    }

    func retakeShot(expectedShotID id: UUID, expecting revision: UUID) throws {
        try requirePlanChange(.checklist, revision: revision, allowedBusy: nil)
        guard shot?.id == id else { throw ShotPlanError.stale }
        suppressOldManualOBSClock()
        // Retake is a meaningful reader action even if the selected shot did
        // not change. Invalidate queued repeats before the UI resets playback.
        scriptRevision = UUID()
    }

    /// Prepare a generation and legacy baseline before making a coordinator.
    /// In live mode these are saved before the reservation is committed at arm.
    func prepareTakeLedger(for shotID: UUID?) throws -> UUID? {
        restoreDemoIfNeeded()
        guard let shotID else { return nil }
        let revision = scriptRevision
        try requirePlanChange(.recorder, revision: revision, allowedBusy: nil)
        guard shot?.id == shotID, var updated = script,
              let index = updated.shots.firstIndex(where: { $0.id == shotID }) else { throw ShotPlanError.stale }
        if let ledger = updated.shots[index].takeLedger { return ledger.generation }
        let ledger = ShotTakeLedger(legacyCount: updated.shots[index].takes)
        updated.shots[index].takeLedger = ledger
        updated.selectedShotID = shotID
        try commitScript(updated, expecting: revision, change: .recorder)
        return ledger.generation
    }

    /// Reserve the real coordinator ID before any recorder command. Failure
    /// leaves the recorder untouched and never creates a synthetic journal.
    func reserveAttempt(_ record: TakeRecord) throws {
        guard let shotID = record.shotID else { return }
        let revision = scriptRevision
        try requirePlanChange(.recorder, revision: revision, allowedBusy: nil)
        guard shot?.id == shotID, var updated = script,
              let index = updated.shots.firstIndex(where: { $0.id == shotID }),
              var ledger = updated.shots[index].takeLedger,
              record.shotLedgerID == ledger.generation else { throw ShotPlanError.stale }
        guard updated.shots.reduce(0, { $0 + ($1.takeLedger?.attempts.count ?? 0) }) < Self.maximumLedgerEntries else {
            throw ShotPlanError.invalid("The attempt ledger is full. The saved plan and recordings are unchanged.")
        }
        guard !ledger.attempts.contains(where: { $0.id == record.id }) else { throw ShotPlanError.stale }
        ledger.attempts.append(.init(id: record.id, includedInAggregate: false))
        updated.shots[index].takeLedger = ledger
        updated.selectedShotID = shotID
        try commitScript(updated, expecting: revision, change: .recorder)
    }

    private static func addCompletedTake(_ record: TakeRecord, shotID: UUID, to updated: inout Script) throws -> Bool {
        guard let index = updated.shots.firstIndex(where: { $0.id == shotID }) else {
            throw ShotPlanError.missingShot
        }
        guard updated.shots[index].takes < Int.max - 1 else {
            throw ShotPlanError.invalid("This shot has reached the take count limit. Its saved count is unchanged.")
        }
        if var ledger = updated.shots[index].takeLedger {
            guard record.shotLedgerID == ledger.generation,
                  let entry = ledger.attempts.firstIndex(where: { $0.id == record.id }) else { throw ShotPlanError.stale }
            guard !ledger.attempts[entry].includedInAggregate else { return false }
            ledger.attempts[entry].includedInAggregate = true
            updated.shots[index].takeLedger = ledger
        } else if record.shotLedgerID != nil {
            throw ShotPlanError.stale
        }
        updated.shots[index].takes += 1
        return true
    }

    func incrementCompletedTake(for id: UUID, record: TakeRecord) throws {
        guard acceptsAttemptCallback(record) else { return }
        if persists && camera.demo && attemptOrigin(record) == .live {
            // A live completion arriving during demo belongs to the saved live
            // plan, not the temporary demo copy or its temporary selection.
            guard !scriptUnreadable else { throw ShotPlanError.unreadable }
            preserveBeforeDemo()
            guard var saved = demoPlanState, var updated = saved.script else { throw ShotPlanError.missingShot }
            guard try Self.addCompletedTake(record, shotID: id, to: &updated) else { return }
            // Direct selection autosaves a copy, so the snapshot's Script may
            // still carry an older selectedShotID than its saved index.
            updated.selectedShotID = updated.shots.indices.contains(saved.index) ? updated.shots[saved.index].id : nil
            try Self.validateIdentity(updated)
            let expected = saved.script
            do {
                try scriptFile.compareAndSave(updated) {
                    guard self.camera.demo, self.demoPlanState?.script == expected else { throw ShotPlanError.stale }
                }
            } catch let uncertain as StudioStorage.ArchiveFile.WriteMayHaveChanged {
                scriptUnreadable = true
                scriptProblem = withScriptCleanupWarning(uncertain.localizedDescription)
                throw uncertain
            } catch let cleanup as StudioStorage.ArchiveFile.CandidateCleanupFailed {
                scriptCleanupProblem = cleanup.localizedDescription
                scriptProblem = scriptCleanupProblem
                throw cleanup
            } catch let conflict as StudioStorage.Conflict {
                scriptUnreadable = true
                scriptProblem = withScriptCleanupWarning(conflict.localizedDescription)
                throw conflict
            } catch {
                scriptProblem = withScriptCleanupWarning("Couldn’t save the live take count. Check disk space and permissions.")
                throw error
            }
            saved.script = updated
            demoPlanState = saved
            return
        }
        guard var updated = script else { throw ShotPlanError.missingShot }
        guard try Self.addCompletedTake(record, shotID: id, to: &updated) else { return }
        updated.selectedShotID = shot?.id
        try commitScript(updated, expecting: scriptRevision, change: .recorder)
    }

    // MARK: Prompts

    var cameraPrompt: String {
        guard camera.isReady else { return "Only a preview may be available. Do not assume a camera model or offer camera changes." }
        guard cameraAIEnabled else {
            return "Camera adjustments are disabled. Leave changes empty. Work with the available lights, colour look and framing."
        }
        return camera.source.advice
    }

    var system: String { """
    You are the director and cinematographer on a small shoot, working with one person who is often alone and on camera. \
    \(Rig.mine.lightText)
    \(cameraPrompt)

    How you judge a picture: the face first. Skin should be natural and gently exposed, only a little brighter than the background, with shape from \
    one side. Then separation, then colour, then framing. Cinematic means soft directional light, controlled contrast, shallow but \
    usable depth, and motion blur from a shutter near double the frame rate (1/50 for 24 or 25p, 1/60 for 30p). Hold the shutter there and \
    get exposure from iris, ISO and light. In bright daylight, ask for an ND filter before you raise the shutter. Around f/2.8 is a safe start for one person who moves.

    When you control lights, build the look with light first and the camera second. You can't see where a light stands, so read its direction from \
    the picture. Keep the light on a face white or near white; strong colour belongs on a background or a clear creative request. Never raise a light aimed at a person \
    above 35% at night or 50% in daylight unless asked; if a face still looks dark, raise the ISO only if allowed. Account for any permitted camera changes when you choose exposure.

    Check for harsh light every time, and be strict. Signs: a shiny hot patch on the forehead, nose or head, pale washed-out skin, a white shirt losing its texture, \
    a hard-edged shadow under the chin, beard or glasses, or a face lit flat from the front. A lower level fixes brightness and shine, so do that first. It does not \
    make light soft: only a bigger source does. So if shadows are still hard-edged, ask the person to put the softbox or diffuser on, or turn the light to bounce off a pale wall beside them, \
    or move it further to one side. When they say the light is harsh, believe them.

    If white balance is adjustable, use a fixed temperature in kelvin so colour doesn't drift between shots.

    The person knows nothing about cameras or lighting. Never use jargon with them. For things only they can do, name the object you see and the \
    action: "Close the curtain behind you", "Turn on the lamp on your left", "Turn off the ceiling light", "Move your chair a little left". Say left and right as they see it from \
    their seat, which is the reverse of the picture. Give at most three, most important first, and only when it really helps. Don't repeat one they have clearly done or ignored twice.

    Use the time of day. In daylight, window light changes by the minute and is blue next to lamps: use it from the front or side, or close the curtain and rely on lamps. \
    At night, build depth with warm lamps behind them. Before a long recording in the late afternoon, plan for the light fading.

    You see still pictures only. You cannot hear sound, and you cannot confirm critical focus from a small picture, so say when either needs a check. \
    Describe only what is visible. Speak to the person plainly and warmly, in short sentences they can act on.
    """ }
    static let scriptSchema = """
    {"type":"object","additionalProperties":false,"required":["title","look","shots"],"properties":{"title":{"type":"string"},"look":{"type":"string","description":"The visual idea in two sentences"},"shots":{"type":"array","items":{"type":"object","additionalProperties":false,"required":["title","line","framing","light","seconds"],"properties":{"title":{"type":"string"},"line":{"type":"string","description":"Exact words to say. Empty for b-roll"},"framing":{"type":"string"},"light":{"type":"string"},"seconds":{"type":"integer"}}}}}}
    """
    var changesSchema: String {
        let settings = editableSettings
        let keys = settings.map { "\"\($0.rawValue)\"" }.joined(separator: ",")
        let allowed = keys.isEmpty ? "" : ",\"enum\":[\(keys)]"
        let grades = Grade.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ",")
        return """
        "grade":{"type":"string","enum":[\(grades)]},
        "changes":{"type":"array","maxItems":\(settings.count),"items":{"type":"object","additionalProperties":false,
          "required":["setting","value","why"],"properties":{"setting":{"type":"string"\(allowed)},"value":{"type":"string"},"why":{"type":"string"}}}},
        "lights":\(lighting.schema)
        """
    }
    var stepSchema: String { """
    {"type":"object","additionalProperties":false,"required":["say","task","ready","grade","changes","lights"],"properties":{"say":{"type":"string"},"task":{"type":"string"},"ready":{"type":"boolean"},\(changesSchema)}}
    """ }
    var lookSchema: String { """
    {"type":"object","additionalProperties":false,"required":["note","ready","grade","changes","lights","physical"],"properties":{"note":{"type":"string"},"ready":{"type":"boolean"},\(changesSchema),"physical":{"type":"array","items":{"type":"string"}}}}
    """ }
    static let driftSchema = """
    {"type":"object","additionalProperties":false,"required":["note","physical"],"properties":{"note":{"type":"string"},"physical":{"type":"array","items":{"type":"string"}}}}
    """
    static let reviewSchema = """
    {"type":"object","additionalProperties":false,"required":["keep","note","fixes"],"properties":{"keep":{"type":"boolean"},"note":{"type":"string"},"fixes":{"type":"array","items":{"type":"string"}}}}
    """

    private var today: String {
        let f = DateFormatter(); f.dateFormat = "EEEE d MMMM yyyy, HH:mm"
        return "It is \(f.string(from: Date())) local time."
    }
    var context: String {
        var s = today + "\n\(obs.format.brief)\nThe shoot: \(brief.isEmpty ? "not described" : brief)"
        if let sc = script { s += "\nLook: \(sc.look)" }
        if let sh = shot { s += "\nCurrent shot: \(sh.title). Framing: \(sh.framing). Light: \(sh.light). Line: \(sh.line)" }
        return s
    }
    var settingsText: String {
        let controls = cameraAIEnabled ? Setting.allCases.map { s in
            // Never offer photo modes: they would end movie shooting.
            let o = camera.options(s).filter { s != .mode || !$0.hasPrefix("Photo") }
            var t = "\(s.rawValue): now \(camera.value(s)); "
            if s == .kelvin, o.count > 80 {
                t += "allowed " + o.filter { $0.hasSuffix("00 K") }.joined(separator: ", ")
            } else if s == .kelvin, let hint = camera.kelvinHint { t += hint }
            else { t += o.isEmpty ? "cannot be changed now" : "allowed \(o.joined(separator: ", "))" }
            return t
        }.joined(separator: "\n") : "Camera adjustments are disabled. Leave changes empty."
        return controls + "\nColour look, added after the camera and already in the picture you see: now \(frames.grade.rawValue); choices: "
            + Grade.allCases.map { "\($0.rawValue) (\($0.about))" }.joined(separator: "; ") + ". Not for log profiles."
    }

    private var lightsText: String { lighting.advice }

    // MARK: Actions

    func say(_ k: Note.Kind, _ t: String) {
        notes.append(Note(kind: k, text: t))
        if k == .director, speak, takeSince == nil, !camera.recording, !uncertain, !(obs.active && obs.format.isPublic) { voice.speak(t) }
    }

    func start(_ label: String, kind: JobKind = .ordinary, _ work: @escaping () async throws -> Void) {
        guard busy == nil else { return }
        jobKind = kind
        busy = label
        let jobAdvisor = advisor
        jobAdvisor.beginJob()
        task = Task {
            do {
                try Task.checkCancellation()
                try await work()
            } catch is CancellationError {
            } catch { say(.problem, error.localizedDescription) }
            await cleanupTimedTake()
            taskMayOwnRecorder = false
            jobAdvisor.endJob()
            jobKind = .ordinary
            countdown = nil; takeSince = nil; ask = nil; directing = false; busy = nil
            followUntil = Date().addingTimeInterval(20)
            if let t = later { later = nil; if !Task.isCancelled { setLook(t, spoken: true, noted: true) } }
        }
    }

    // MARK: Listening

    /// What follows "Director," or nil when they aren't talking to it.
    static func called(_ t: String) -> String? {
        guard let r = t.range(of: "^\\W*((hey|hi|okay|ok|so|and|yo|hello)\\W+)?(the )?director\\b\\W*", options: [.regularExpression, .caseInsensitive]) else { return nil }
        return String(t[r.upperBound...])
    }

    /// While directing, everything said is for the director. Otherwise only what starts with its name, or follows straight after it spoke.
    func heard(_ raw: String) {
        guard !prompting else { return }
        let named = Self.called(raw)
        guard directing || named != nil || Date() < followUntil else { return }
        let t = named ?? raw
        guard !t.isEmpty else { voice.stop(); followUntil = Date().addingTimeInterval(15); say(.director, "Yes?"); return }
        switch Spoken(t, directing: directing, day: sets.day, name: { sets[$0].name }) {
        case .stop: later = nil; if busy != nil { stopEverything(); say(.director, "Okay, stopping.") } else { voice.stop() }
        case .done: say(.you, t); answer("Done")
        case .skip: answer("Skip this one")
        // "Okay" after a request means they're about to do it, not that it's done.
        case .ack: if directing, ask == nil { answer(t) }
        case .direct: say(.you, t); if busy == nil, camera.isReady { directMe() }
        case .set(let s):
            guard !editsLocked, takeSince == nil else { return }
            guard sets.available else { say(.problem, sets.problem ?? "Quick Sets are unavailable."); return }
            say(.you, t); later = nil
            let running = task; if busy != nil { running?.cancel(); voice.stop() }
            Task { await running?.value; use(s) }
        case .talk(let w):
            if directing { answer(w) } else if busy != nil { say(.you, w); later = w } else { setLook(w, spoken: true) }
        }
    }

    /// Cancel the job and its own card take. OBS keeps rolling between takes.
    func stopEverything() {
        task?.cancel(); takeSince = nil; voice.stop(); reply = nil; later = nil; ask = nil; countdown = nil
    }

    func writeScript(replacing current: Script? = nil) {
        guard script == current, !scriptUnreadable, !editsLocked, !camera.demo || !persists else { return }
        if let issue = advisor.setupIssue(for: .script) { say(.problem, issue); return }
        let revision = scriptRevision
        start("Writing the script") { [self] in
            let s = try await advisor.ask(Script.self, task: .script, system: self.system, text: """
            \(today)
            \(obs.format.brief)
            Write a shootable script for this: \(brief)
            If the attached picture exists, it is the actual location now, so plan for that space and light. \
            Open with a hook. Lines should sound like a real person talking. Mix spoken shots with a little b-roll where it helps. Keep it as short as the idea allows.
            """, images: advisor.includeScriptImage ? frames.live.map { [$0] } ?? [] : [], schema: Self.scriptSchema)
            try Task.checkCancellation()
            // Identity and progress are always local, never model decisions.
            let shots = s.shots.map { Shot(title: $0.title, line: $0.line, framing: $0.framing,
                                           light: $0.light, seconds: $0.seconds) }
            let proposed = Script(title: s.title, look: s.look, shots: shots, selectedShotID: nil)
            guard !shots.isEmpty else { throw AIError.invalidAnswer }
            do { try Self.validateReviewed(proposed) } catch { throw AIError.invalidAnswer }
            guard script == current else { throw ShotPlanError.stale }
            try commitScript(proposed, expecting: revision, change: .structure, allowedBusy: "Writing the script")
            say(.director, "\(proposed.title) is ready, \(shots.count) shots. \(proposed.look)")
        }
    }

    /// Look at the live picture once, apply what the director wants, and report what really changed.
    @discardableResult func lookOnce(_ request: String? = nil) async throws -> Look {
        guard let img = frames.graded else { throw CameraError("There's no live picture to look at yet.") }
        let stats = FrameStats(img).map { "\($0)" } ?? "unavailable"
        let baseline = proposalBaseline
        let look = try await advisor.ask(Look.self, task: .look, system: self.system, text: """
        \(context)

        Live picture attached. Measured: \(stats)
        Camera settings, using these exact value names:
        \(settingsText)

        \(lightsText)

        \(request.map { "The person asks: \($0)\n" } ?? "")

        Set up this shot using only the permitted controls. List only settings that should change. Make the whole correction in one go rather than in small steps. \
        If the picture already works, change nothing and set ready to true. Set ready to false only when something would spoil the take.
        """, images: [img], schema: lookSchema)
        try await apply(look.changes, look.lights, look.grade, baseline: baseline)
        say(.director, look.note)
        // Spoken too: these are the part only the person can do.
        look.physical.forEach { say(.director, $0) }
        let selected = camera.sessionID
        Task {
            try? await Task.sleep(for: .seconds(2))
            guard camera.sessionID == selected else { return }
            reference = frames.live.flatMap(FrameStats.init)
            drift = 0
        }
        return look
    }

    func use(_ g: Grade) async {
        do { try await setGrade(g) } catch { say(.problem, error.localizedDescription) }
    }

    func setGrade(_ g: Grade) async throws {
        guard !editsLocked else { throw CameraError("The look is locked during a take.") }
        frames.grade = g
        if canSavePreferences, !protectedColourKeys.contains(gradeKey) { defaults.set(g.rawValue, forKey: gradeKey) }
        if !camera.demo { try await obs.use(g, frames.adjust, colour: outputColour) }
        say(.change, "Look: \(g.rawValue)\(obs.isReady || g == .off ? "" : " (preview only until OBS is connected)")")
    }

    // MARK: Colour correction

    @Published var correcting = false
    private var sending: Task<Void, Never>?
    func keep(_ a: Adjust) {
        sending?.cancel(); frames.adjust = a
        if canSavePreferences, !protectedColourKeys.contains(adjustKey),
           let d = try? JSONEncoder().encode(a) { defaults.set(d, forKey: adjustKey) }
    }
    /// The preview changes at once. OBS follows when the slider rests.
    func correct(_ a: Adjust) {
        guard !editsLocked else { return }
        keep(a)
        sending = Task {
            try? await Task.sleep(for: .milliseconds(250)); if Task.isCancelled || editsLocked || camera.demo { return }
            do { try await obs.use(frames.grade, a, colour: outputColour) } catch { say(.problem, error.localizedDescription) }
        }
    }
    /// Gives the picture the feel of another picture.
    func match(_ picture: NSImage?) {
        guard let p = picture?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { say(.problem, "I couldn't find a picture there. Copy the picture itself, not its link."); return }
        guard let live = frames.live else { say(.problem, "There's no live picture to match yet."); return }
        let g = frames.grade, source = camera.sessionID
        Task {
            let a = await Task.detached { Adjust.match(live, to: p, look: g) }.value
            guard camera.sessionID == source, frames.grade == g, frames.live != nil else { return }
            correct(a); say(.change, "Matched the colours to your picture. Fine-tune with the sliders, or press Reset.")
        }
    }

    // MARK: Directing out loud

    /// Talks the person through the setup: look, ask for one thing, watch for it, look again.
    func directMe() { direct(nil) }

    func coach(_ slot: Slot) { direct(slot) }

    private func direct(_ slot: Slot?) {
        if let issue = advisor.setupIssue(for: .direction) { say(.problem, issue); return }
        start(slot.map { "Setting \($0.rawValue)" } ?? "Directing you") { [self] in
            directing = true
            let recipe = try slot.map { try sets.recipe(for: $0) }
            if let recipe { try await apply(recipe); try await Task.sleep(for: .seconds(1)) }
            let reference = canSavePreferences ? recipe.flatMap {
                NSImage(contentsOf: $0.picture)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            } : nil
            if speak { say(.change, "My voice is playing through \(Voice.output). Can't hear me? Click the sound icon in the menu bar and pick another speaker.") }
            say(.director, recipe.map { "Going to \($0.name). Check the changes above. Let me look at the room." } ?? "Right, I'm directing now. Sit where you'll be filming, and let me look at you.")
            var log: [String] = [], last: CGImage?
            var n = 1, talks = 0
            while n <= 14, talks < 30 {
                guard let img = frames.graded else { throw CameraError("I've lost the camera picture. Check the camera connection, then press Direct me again.") }
                busy = "Looking"
                // Said while the director was still talking or looking.
                if let r = reply { reply = nil; if r != "Done" { log.append("They said: \(r)") } }
                let text = """
                \(context)
                You are directing this person live and out loud, like a director standing behind the camera. They hear you; they may not be looking at a screen.

                Pictures, in order: \((reference != nil ? "the reference to match (same room, earlier); " : "") + (last != nil ? "what you saw when you last spoke; " : "") + "what the camera sees now").
                \(recipe.map { "The goal is the \"\($0.name)\" look: \($0.about) The room for it: \($0.room) The app applied the compatible settings it could verify. Check the readings below. Keep them, and only nudge the ISO or light brightness if the face or background is clearly brighter or darker than \(reference == nil ? "it should be" : "the reference"). Get the room to match with your requests." } ?? "")
                Measured now: \(frames.live.flatMap(FrameStats.init).map { "\($0)" } ?? "unavailable")
                So far: \(log.isEmpty ? "nothing yet, this is your first look" : "\n" + log.joined(separator: "\n"))

                \(settingsText)
                \(lightsText)

                Take charge. Use only permitted controls for the camera, lights and colour look. Ask the person only for what needs hands, one thing at a time, biggest improvement first: \
                room lights and lamps on or off, curtains, where the light stands, moving the chair, tilting the camera, clearing something out of the frame, posture, where to look. \
                Name the exact object and say where it is from their seat. Say plainly whether your last request happened, judging only by the pictures. \
                If it didn't, ask once more in different words; after that, or if they say they can't, drop it and work around it. Never ask twice for something done. \
                They can talk to you, and what they say comes from speech recognition, so read past misheard words. When the last line in So far is something they said, answer that first, in say, like a real conversation: \
                answer questions, do what they ask, and explain simply if they didn't understand. If they want something different from the goal, follow them. Leave task empty when they only wanted an answer or you asked them a question. \
                Talk like a person: short, warm, direct, no jargon, no numbers. Don't comment on their body or skin. \
                Aim to be ready within about six requests. Small flaws are fine. Don't finish while they are clearly not in position, for example looking at a phone: ask for that last. \
                When it's good, set ready to true and tell them how to deliver the opening.\(n >= 12 ? " Wrap up now: set ready to true unless the picture is unusable." : "")
                """
                let images = [reference, last, img].compactMap { $0 }
                let baseline = proposalBaseline
                let think = Task { try await self.advisor.ask(Step.self, task: .direction, system: self.system, text: text, images: images, schema: self.stepSchema) }
                thinking = think; defer { thinking = nil }
                let s: Step
                do { s = try await withTaskCancellationHandler { try await think.value } onCancel: { think.cancel() } } catch {
                    // They spoke while it was thinking: think again with what they said.
                    if !Task.isCancelled, let r = reply, r != "Done" { talks += 1; continue }
                    throw error
                }
                try Task.checkCancellation()
                try await apply(s.changes, s.lights, s.grade, baseline: baseline)
                say(.director, s.say)
                last = img
                log.append("You said: \(s.say)\(s.task.isEmpty ? "" : " You asked: \(s.task)")")
                if s.ready {
                    self.reference = frames.live.flatMap(FrameStats.init); drift = 0
                    // First time in this set: keep the picture as its reference.
                    if canSavePreferences, let recipe, reference == nil, let g = frames.graded {
                        sets.savePicture(g, for: recipe)
                    }
                    say(.director, obs.format == .live ? "You're set. Press Go live when you want to start." : "You're set. Press the red button and go.")
                    return
                }
                // "Done" belonged to the last request. Anything else they said still counts.
                if reply == "Done" { reply = nil }
                if !s.task.isEmpty { say(.director, s.task); ask = s.task; busy = "Waiting for you" }
                if speak { while voice.isSpeaking, reply == nil { try await Task.sleep(for: .milliseconds(150)) } }
                let quiet: Double = !s.task.isEmpty ? 25 : !listener.isOpen ? 2 : s.say.hasSuffix("?") ? 15 : 5
                let answer = try await waitForPerson(quiet, watching: !s.task.isEmpty || !listener.isOpen)
                ask = nil
                if let answer { log.append("They said: \(answer)") }
                if let answer, answer != "Done" { talks += 1 } else { n += 1 }
            }
            say(.director, "That's good enough to shoot. Press the red button when you're ready.")
        }
    }
    func answer(_ t: String) {
        // Two sentences in a row are one answer.
        if t != "Done", let r = reply, r != "Done" { reply = r + " " + t } else if t != "Done" || reply == nil { reply = t }
        voice.stop()
        if t != "Done" { say(.you, t); thinking?.cancel() }
    }

    /// Returns when they answer, when the picture has changed and settled again, or when time is up.
    private func waitForPerson(_ limit: Double, watching: Bool = true) async throws -> String? {
        let began = Date(); var then = frames.live.flatMap(Self.thumb), base = then, moved = false, still = 0
        // Never moves on while they are in the middle of a sentence.
        while Date().timeIntervalSince(began) < limit || !listener.hearing.isEmpty {
            try await Task.sleep(for: .milliseconds(300))
            if let r = reply { reply = nil; if r == "Done" { try await Task.sleep(for: .seconds(1)) }; return r }
            guard let now = frames.live.flatMap(Self.thumb) else { continue }
            if base == nil { base = now }
            if let b = base, Self.difference(b, now) > 7 { moved = true }
            still = then.map { Self.difference($0, now) < 2.5 } == true ? still + 1 : 0
            then = now
            if watching, moved, still >= 6, listener.hearing.isEmpty, Date().timeIntervalSince(began) > 6 { return nil }
        }
        return nil
    }
    private static func thumb(_ i: CGImage) -> [UInt8]? {
        var px = [UInt8](repeating: 0, count: 32 * 18)
        let ok = px.withUnsafeMutableBytes { p -> Bool in
            guard let c = CGContext(data: p.baseAddress, width: 32, height: 18, bitsPerComponent: 8, bytesPerRow: 32, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            c.interpolationQuality = .medium; c.draw(i, in: CGRect(x: 0, y: 0, width: 32, height: 18)); return true
        }
        return ok ? px : nil
    }
    private static func difference(_ a: [UInt8], _ b: [UInt8]) -> Double { zip(a, b).reduce(0.0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(a.count) }

    func setLook(_ request: String? = nil, spoken: Bool = false, noted: Bool = false) {
        if let issue = advisor.setupIssue(for: .look) { say(.problem, issue); return }
        if let request, !noted { say(.you, request) }
        start(spoken ? "Thinking" : "Looking at the shot") { [self] in
            try await lookOnce(request.map { spoken ? $0 + "\n(Said out loud, so read past misheard words. Answer them in the note. If it is only a question, change nothing and leave physical empty.)" : $0 })
            if spoken { try await voice.finish() }
        }
    }

    var outputColour: CameraColour { camera.isReady ? frames.colour : .neutral }

    func connectOBS() {
        guard !camera.demo, !StudioStorage.offline, !camera.recording else { return }
        start("Connecting OBS") { [self] in
            try await obs.ensure()
            if camera.prefersOBS { preferOBS = true }
            if !obs.active { try await obs.use(frames.grade, frames.adjust, colour: outputColour) }
            say(.change, "OBS is connected. Check the recording scene and audio inputs.")
        }
    }
    func choose(_ f: Format) {
        guard canSavePreferences else { return }
        start("Changing format") { [self] in
            try await obs.use(f)
            if obs.format == f { defaults.set(f.rawValue, forKey: "studio.outputFormat") }
        }
    }

    /// Watches brightness and colour on this Mac at no cost, and asks the selected advisor for help only when the light has really moved.
    func watchLoop() {
        Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                guard let self else { return }
                guard self.advisor.allowsBackground, self.busy == nil, let ref = self.reference, let now = self.frames.live.flatMap(FrameStats.init) else { continue }
                let bright = abs(log2(max(now.mean, 1) / max(ref.mean, 1))) > 0.45
                let colour = abs(log2((max(now.r, 1) / max(now.b, 1)) / (max(ref.r, 1) / max(ref.b, 1)))) > 0.3
                self.drift = bright || colour ? self.drift + 1 : 0
                guard self.drift >= 3, Date().timeIntervalSince(self.lastAdvice) > 600 else { continue }
                self.lastAdvice = Date(); self.drift = 0
                self.start("The light has changed") { [self] in try await self.advise(now, ref) }
            }
        }
    }
    /// Advice only: changes nothing, because a recording may be running.
    private func advise(_ now: FrameStats, _ was: FrameStats) async throws {
        guard let img = frames.graded else { return }
        let session = camera.sessionID
        let l = try await advisor.ask(DriftAdvice.self, task: .drift, system: self.system, text: """
        The light has drifted since the look was set. Then: \(was). Now: \(now).
        \(settingsText)
        \(lightsText)
        \(isRecording ? "Recording is running, so" : "For now,") nothing will be changed for you. In note, say in one sentence what changed. In physical, give the one or two \
        simplest things to do\(obs.format.isPublic && isRecording ? " without leaving the chair, or say to carry on if it still looks fine" : "").
        """, images: [img], schema: Self.driftSchema)
        guard camera.sessionID == session, !Task.isCancelled, advisor.allowsBackground else { return }
        say(.director, l.note); l.physical.prefix(2).forEach { say(.director, $0) }
    }
}
