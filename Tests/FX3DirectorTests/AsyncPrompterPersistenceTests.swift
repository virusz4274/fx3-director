import Darwin
import Foundation
import StudioCore
import Testing
@testable import FX3Director

/// Each opening is an ordered write attempt. Holds run only on the storage
/// worker: a regression that invokes the hook on the main thread fails rather
/// than parking the UI actor on a semaphore.
private final class PrompterWriteProbe: @unchecked Sendable {
    private enum ProbeError: Error { case calledOnMainThread }
    private let lock = NSLock()
    private let holds: [Int: DispatchSemaphore]
    private let failOpen: Set<Int>
    private let failAfterInstall: Set<Int>
    private let failAfterCoordination: Set<Int>
    private var released = Set<Int>()
    private var openings = 0
    private var installations = 0
    private var coordinations = 0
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

    var coordinatedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return coordinations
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
            coordinations += 1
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

/// An in-memory recorder. Its model never discovers or connects to equipment.
@MainActor private final class PrompterFixtureCamera: TetherCamera, CameraMovie {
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

@MainActor private func waitForPrompterFixture(_ condition: @MainActor () -> Bool) async throws {
    for _ in 0..<500 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw CameraError("Timed out waiting for the isolated prompter fixture.")
}

@MainActor private final class AsyncPrompterFixture {
    let root: URL
    let suite: String
    let defaults: UserDefaults
    let probe: PrompterWriteProbe
    let recorder: PrompterFixtureCamera
    let camera: Camera
    let director: Director
    let session: PrompterSession

    var file: URL { root.appendingPathComponent("prompter.v1.json") }

    init(probe: PrompterWriteProbe, initialSettings: Data? = nil) throws {
        let root = TestScratch.parent.appendingPathComponent("AsyncPrompter-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        if let initialSettings {
            try initialSettings.write(to: root.appendingPathComponent("prompter.v1.json"), options: .withoutOverwriting)
        }
        let suite = "AsyncPrompterPersistence.\(UUID())"
        guard let defaults = UserDefaults(suiteName: suite) else {
            try? FileManager.default.removeItem(at: root)
            throw CameraError("Could not create isolated fixture preferences.")
        }
        let frames = FrameStore()
        let phones = BlackmagicPhones(defaults: defaults, makeChannel: { nil })
        let camera = Camera(frames: frames, phones: phones)
        camera.wantsLiveView = false
        let obs = OBS { _, _ in throw CameraError("Unexpected OBS request in prompter fixture") }
        let director = Director(camera: camera, frames: frames, obs: obs, defaults: defaults, directory: root)
        director.speak = false
        let speech = PrompterSpeech { _, _, _ in throw PrompterSpeechError("Unexpected microphone request") }
        let web = PrompterWeb(address: { nil })
        let session = PrompterSession(director: director, directory: root, speech: speech, web: web,
                                      settingsWriteHook: probe.check)
        self.root = root
        self.suite = suite
        self.defaults = defaults
        self.probe = probe
        self.recorder = PrompterFixtureCamera()
        self.camera = camera
        self.director = director
        self.session = session
    }

    func connectSyntheticRecorder() async throws {
        let recorder = recorder
        let model = TetherModel(name: "In-memory prompter test recorder", setup: "", make: { recorder })
        let source = CameraSource(id: "fixture.async-prompter", name: model.name, model: model)
        await camera.select(source, connect: false)
        camera.wantsLiveView = false
        camera.tether.connect(model, demo: false, preview: false)
        try await waitForPrompterFixture { self.camera.isReady && self.camera.canRecord }
    }

    func savedJSON() throws -> [String: Any] {
        let value = try JSONSerialization.jsonObject(with: Data(contentsOf: file))
        return try #require(value as? [String: Any])
    }

    func savedMicrophone() throws -> String {
        try #require(savedJSON()["microphoneID"] as? String)
    }

    func fileInfo() throws -> stat {
        var info = stat()
        guard file.path.withCString({ Darwin.lstat($0, &info) }) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return info
    }

    /// Replace only this fixture's archive, without using file coordination.
    func replaceArchive(with bytes: Data) throws {
        let replacement = root.appendingPathComponent("external-\(UUID()).json")
        try bytes.write(to: replacement, options: .withoutOverwriting)
        let status = replacement.path.withCString { source in
            file.path.withCString { destination in Darwin.rename(source, destination) }
        }
        guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    func drainSettings() async throws {
        probe.releaseAll()
        try await waitForPrompterFixture { self.session.settingsWritesAreIdleForTesting }
        await session.waitForSettingsWrites()
        #expect(session.settingsWritesAreIdleForTesting)
    }

    func cleanup() {
        // Always unblock a failed test. Never remove the fixture under a worker
        // or under an unfinished recorder job that could enqueue journal work.
        probe.releaseAll()
        session.end(resumeDirector: false)
        director.stopEverything()
        director.observationMonitor?.cancel()
        director.takeMonitor?.cancel()
        camera.shutdown()
        defaults.removePersistentDomain(forName: suite)
        if session.settingsWritesAreIdleForTesting && director.historyStore.isIdleForTests &&
            camera.tether.phase == .idle && director.busy == nil && !director.recorderBusy {
            try? FileManager.default.removeItem(at: root)
        }
    }
}

@MainActor private func syntheticHistoryRecord(_ f: AsyncPrompterFixture) -> TakeRecord {
    let id = f.camera.sessionID
    let route = RecordingRoute(destination: .card, camera: id, recorder: id, format: "", since: nil)
    return TakeCoordinator(route: route, owner: .manual, shotID: nil, title: "Synthetic quit risk").record
}

@MainActor private func failSyntheticHistory(_ f: AsyncPrompterFixture, _ record: TakeRecord) {
    // The synchronous test seam creates a history risk without a real journal
    // write or a camera operation.
    f.director.historyStore.record(record, persist: true, writer: { _ in throw CameraError("Synthetic history failure") })
}

@Test @MainActor func prompterCoalescesRapidEditsAndDoesNotAcknowledgeANewerPendingSnapshot() async throws {
    let probe = PrompterWriteProbe(hold: [1, 2])
    let f = try AsyncPrompterFixture(probe: probe)
    defer { f.cleanup() }
    let s = f.session
    s.microphoneID = "first"
    try await waitForPrompterFixture { probe.openedCount == 1 }
    #expect(s.settingsSaveStatus == .saving && !s.settingsWritesAreIdleForTesting)
    let firstRevision = s.settingsWriteRevision

    s.microphoneID = "intermediate"
    s.layout = PrompterLayout(size: 52, mirrored: true)
    s.microphoneID = "newest"
    s.savePreset("Newest")
    let newestRevision = s.settingsWriteRevision
    #expect(newestRevision != firstRevision && s.settingsSaveStatus == .saving)

    var drainStarted = false
    var drainReturned = false
    let drain = Task { @MainActor in
        drainStarted = true
        await s.waitForSettingsWrites()
        drainReturned = true
    }
    try await waitForPrompterFixture { drainStarted }
    #expect(!drainReturned)
    probe.release(1)
    // Write 2 is submitted only by the first main-actor acknowledgement, so
    // its opening proves that acknowledgement ran while the latest is pending.
    try await waitForPrompterFixture { probe.openedCount == 2 }
    #expect(try f.savedMicrophone() == "first")
    #expect(s.microphoneID == "newest" && s.settingsSaveStatus == .saving)
    #expect(s.settingsWriteRevision == newestRevision && !s.settingsWritesAreIdleForTesting && !drainReturned)

    probe.release(2)
    try await waitForPrompterFixture { drainReturned && s.settingsWritesAreIdleForTesting }
    await drain.value
    #expect(probe.openedCount == 2 && !probe.ranOnMainThread)
    #expect(s.settingsSaveStatus == nil && s.settingsProblem == nil)
    let json = try f.savedJSON()
    #expect(json["microphoneID"] as? String == "newest")
    let layouts = try #require(json["layouts"] as? [String: [String: Any]])
    let overlay = try #require(layouts[PrompterDestination.overlay.rawValue])
    #expect(overlay["size"] as? Double == 52 && overlay["mirrored"] as? Bool == true)
    let presets = try #require(json["presets"] as? [String: [String: Any]])
    let newest = try #require(presets["Newest"])
    #expect(newest["size"] as? Double == 52 && newest["mirrored"] as? Bool == true)
}

@Test @MainActor func liveSettingsFinishingDuringDemoNeverSaveTemporaryDemoEdits() async throws {
    let probe = PrompterWriteProbe(hold: [1])
    let f = try AsyncPrompterFixture(probe: probe)
    defer { f.cleanup() }
    let s = f.session
    s.microphoneID = "live in flight"
    try await waitForPrompterFixture { probe.openedCount == 1 }
    s.layout = PrompterLayout(size: 46, mirrored: true)
    s.microphoneID = "latest live"
    s.savePreset("Live preset")

    s.setDemo(true)
    s.microphoneID = "temporary demo input"
    s.layout = PrompterLayout(size: 60, mirrored: false)
    s.savePreset("Demo preset")
    #expect(s.settingsSaveStatus == .saving && probe.openedCount == 1)
    try await f.drainSettings()
    #expect(probe.openedCount == 2 && !probe.ranOnMainThread)
    #expect(s.microphoneID == "temporary demo input" && s.presetNames == ["Demo preset"])
    #expect(s.settingsSaveStatus == nil && s.settingsProblem == nil)
    #expect(try f.savedMicrophone() == "latest live")

    s.setDemo(false)
    #expect(s.microphoneID == "latest live" && s.presetNames == ["Live preset"])
    #expect(s.layout(for: .overlay) == PrompterLayout(size: 46, mirrored: true))
    let json = try f.savedJSON()
    let presets = try #require(json["presets"] as? [String: [String: Any]])
    #expect(presets["Live preset"] != nil && presets["Demo preset"] == nil)
    #expect(probe.openedCount == 2 && s.settingsWritesAreIdleForTesting)
}

@Test @MainActor func cameraDemoTransitionsAreSynchronizedBeforePrompterEdits() async throws {
    let probe = PrompterWriteProbe()
    let f = try AsyncPrompterFixture(probe: probe)
    defer { f.cleanup() }
    let s = f.session
    s.microphoneID = "live input"
    try await f.drainSettings()
    let liveBytes = try Data(contentsOf: f.file)

    // Simulate a camera-mode change before SwiftUI's onChange is delivered.
    // Sony's in-memory demo does not start discovery or open equipment.
    f.camera.startDemo()
    #expect(f.camera.demo)
    s.microphoneID = "old-mode action"
    #expect(s.microphoneID.isEmpty && s.problem?.contains("try the action again") == true)
    s.microphoneID = "demo input"
    s.layout = PrompterLayout(size: 58, mirrored: true)
    #expect(s.microphoneID == "demo input" && s.settingsWritesAreIdleForTesting)
    #expect(probe.openedCount == 1)
    #expect(try Data(contentsOf: f.file) == liveBytes)

    // Shutdown only this unconnected simulated camera; no discovery is run.
    f.camera.shutdown()
    #expect(!f.camera.demo)
    s.microphoneID = "stale demo action"
    #expect(s.microphoneID == "live input" && s.problem?.contains("try the action again") == true)
    #expect(try Data(contentsOf: f.file) == liveBytes)
    #expect(probe.openedCount == 1)
    s.microphoneID = "new live input"
    try await f.drainSettings()
    #expect(try f.savedMicrophone() == "new live input")
    #expect(probe.openedCount == 2 && s.settingsSaveStatus == nil)
}

@Test(arguments: ["layout", "save preset", "use preset", "remove preset", "display",
                  "voice", "intelligence", "start", "test mic", "play", "delete model", "download model"])
@MainActor func cameraDemoActionGuardsDiscardTheOldModeAction(_ action: String) async throws {
    let probe = PrompterWriteProbe()
    let f = try AsyncPrompterFixture(probe: probe)
    defer { f.cleanup() }
    let s = f.session
    s.choose(.overlay)
    s.layout = PrompterLayout(size: 44, mirrored: true)
    s.savePreset("Live preset")
    try await f.drainSettings()
    let liveBytes = try Data(contentsOf: f.file)
    let liveRevision = s.settingsWriteRevision
    let liveOpenings = probe.openedCount
    // A small fixture file prevents the download case from making any network
    // request even if its guard regresses, and makes accidental deletion visible.
    let modelsDirectory = f.root.appendingPathComponent("Models", isDirectory: true)
    try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: false)
    let modelName = try #require(PrompterIntelligence.e2b.file?.source.lastPathComponent)
    let modelFile = modelsDirectory.appendingPathComponent(modelName)
    let modelBytes = Data("fixture model".utf8)
    try modelBytes.write(to: modelFile, options: .withoutOverwriting)
    if action == "play" {
        s.draft = "Synthetic words"
        s.start()
        #expect(s.active)
    }

    f.camera.startDemo()
    #expect(f.camera.demo)
    switch action {
    case "layout": s.layout = PrompterLayout(size: 60, mirrored: false)
    case "save preset": s.savePreset("Demo preset")
    case "use preset": s.usePreset("Live preset")
    case "remove preset": s.removePreset("Live preset")
    case "display": s.choose(.window)
    case "voice": s.followVoice(true)
    case "intelligence": s.chooseIntelligence(.apple)
    case "start": s.start()
    case "test mic": s.testMic()
    case "play": s.play()
    case "delete model": s.deleteModel(.e2b)
    case "download model": s.downloadModel(.e2b)
    default: Issue.record("Unexpected transition action")
    }
    #expect(s.problem?.contains("try the action again") == true)
    #expect(!s.active && !s.speech.active && !s.testing && !s.followsVoice)
    #expect(s.settingsSaveStatus == nil && s.settingsWriteRevision == liveRevision)
    #expect(s.settingsWritesAreIdleForTesting && probe.openedCount == liveOpenings)
    #expect(try Data(contentsOf: f.file) == liveBytes)
    #expect(try Data(contentsOf: modelFile) == modelBytes)
    #expect(s.models.downloading == nil && s.models.problem == nil)
    f.camera.shutdown()
    s.setDemo(false)
    #expect(s.presetNames == ["Live preset"] && s.layout(for: .overlay).size == 44)
}

@MainActor private func checkPrompterConflictDuringReplacement(identicalBytes: Bool) async throws {
    let baseline = Data(#"{"layouts":{},"presets":{},"microphoneID":"baseline"}"#.utf8)
    let external = identicalBytes ? baseline : Data(#"{"layouts":{},"presets":{},"microphoneID":"other window"}"#.utf8)
    let probe = PrompterWriteProbe(hold: [1])
    let f = try AsyncPrompterFixture(probe: probe, initialSettings: baseline)
    defer { f.cleanup() }
    let s = f.session
    #expect(s.microphoneID == "baseline")
    s.microphoneID = "in flight"
    try await waitForPrompterFixture { probe.openedCount == 1 }
    s.microphoneID = "newest live"

    // The worker already opened the original inode. Even an identical-byte
    // replacement at this point must fail its final identity/byte checks.
    let before = try f.fileInfo()
    try f.replaceArchive(with: external)
    let after = try f.fileInfo()
    #expect(before.st_dev != after.st_dev || before.st_ino != after.st_ino)
    try await f.drainSettings()
    let warning = try #require(s.settingsProblem)
    #expect(warning.contains("changed outside this window"))
    #expect(s.settingsSaveStatus == .needsAttention && s.microphoneID == "newest live")
    #expect(probe.openedCount == 1)
    #expect(try Data(contentsOf: f.file) == external)

    s.setDemo(true)
    s.microphoneID = "temporary demo"
    #expect(s.settingsSaveStatus == .needsAttention && s.settingsProblem == warning)
    s.setDemo(false)
    #expect(s.microphoneID == "newest live" && s.settingsProblem == warning)
    s.microphoneID = "later live edit"
    #expect(s.settingsWritesAreIdleForTesting) // A blocked writer must not even enqueue a retry.
    try await f.drainSettings()
    #expect(s.microphoneID == "later live edit" && s.settingsSaveStatus == .needsAttention)
    #expect(s.settingsProblem == warning && probe.openedCount == 1 && !probe.ranOnMainThread)
    #expect(try Data(contentsOf: f.file) == external)
}

@Test @MainActor func prompterRejectsChangedExternalReplacementAndKeepsLiveEdits() async throws {
    try await checkPrompterConflictDuringReplacement(identicalBytes: false)
}

@Test @MainActor func prompterRejectsIdenticalExternalReplacementDuringAnOpenWrite() async throws {
    try await checkPrompterConflictDuringReplacement(identicalBytes: true)
}

@Test @MainActor func prompterRejectsChangedArchiveBeforeTheNextWriteStarts() async throws {
    let baseline = Data(#"{"layouts":{},"presets":{},"microphoneID":"baseline"}"#.utf8)
    let external = Data(#"{"layouts":{},"presets":{},"microphoneID":"other window"}"#.utf8)
    let probe = PrompterWriteProbe()
    let f = try AsyncPrompterFixture(probe: probe, initialSettings: baseline)
    defer { f.cleanup() }
    let s = f.session
    try f.replaceArchive(with: external)
    s.microphoneID = "local edit"
    try await f.drainSettings()
    #expect(s.settingsSaveStatus == .needsAttention && s.microphoneID == "local edit")
    #expect(s.settingsProblem?.contains("changed outside this window") == true)
    #expect(try Data(contentsOf: f.file) == external)
    s.microphoneID = "later local edit"
    #expect(s.settingsWritesAreIdleForTesting)
    try await f.drainSettings()
    #expect(s.microphoneID == "later local edit" && s.settingsSaveStatus == .needsAttention)
    #expect(probe.openedCount == 0)
    #expect(try Data(contentsOf: f.file) == external)
}

@MainActor private func checkUncertainPrompterWrite(afterCoordination: Bool) async throws {
    let probe = PrompterWriteProbe(hold: [1], failAfterInstall: afterCoordination ? [] : [1],
                                   failAfterCoordination: afterCoordination ? [1] : [])
    let f = try AsyncPrompterFixture(probe: probe)
    defer { f.cleanup() }
    let s = f.session
    s.microphoneID = "installed snapshot"
    try await waitForPrompterFixture { probe.openedCount == 1 }
    s.microphoneID = "latest live snapshot"
    s.setDemo(true)
    s.microphoneID = "demo input"
    try await f.drainSettings()

    let warning = try #require(s.settingsProblem)
    #expect(warning.contains("may have changed while saving") && warning.contains("Inspect"))
    #expect(s.settingsSaveStatus == .needsAttention && s.microphoneID == "demo input")
    #expect(probe.openedCount == 1 && probe.installedCount == 1)
    #expect(probe.coordinatedCount == (afterCoordination ? 1 : 0))
    // This injected fault occurs after install; the test knows what this
    // fixture contains, while the user-facing result must remain uncertain.
    #expect(try f.savedMicrophone() == "installed snapshot")
    let installed = try Data(contentsOf: f.file)

    s.setDemo(false)
    #expect(s.microphoneID == "latest live snapshot" && s.settingsProblem == warning)
    s.microphoneID = "later live snapshot"
    #expect(s.settingsWritesAreIdleForTesting)
    try await f.drainSettings()
    s.setDemo(true)
    s.microphoneID = "another temporary demo input"
    s.setDemo(false)
    #expect(s.microphoneID == "later live snapshot" && s.settingsProblem == warning)
    #expect(s.settingsSaveStatus == .needsAttention && probe.openedCount == 1 && !probe.ranOnMainThread)
    #expect(try Data(contentsOf: f.file) == installed)
}

@Test @MainActor func postInstallPrompterUncertaintySurvivesDemoAndQuarantinesWrites() async throws {
    try await checkUncertainPrompterWrite(afterCoordination: false)
}

@Test @MainActor func postCoordinationPrompterUncertaintySurvivesDemoAndQuarantinesWrites() async throws {
    try await checkUncertainPrompterWrite(afterCoordination: true)
}

@Test @MainActor func failedPrompterWriteDropsPendingButKeepsNewestLiveChangesAndQuitRisk() async throws {
    let probe = PrompterWriteProbe(hold: [1], failOpen: [1])
    let f = try AsyncPrompterFixture(probe: probe)
    defer { f.cleanup() }
    let s = f.session
    s.microphoneID = "first"
    try await waitForPrompterFixture { probe.openedCount == 1 }
    s.microphoneID = "newest queued"
    s.layout = PrompterLayout(size: 50, mirrored: true)
    try await f.drainSettings()
    let warning = try #require(s.settingsProblem)
    #expect(warning.contains("temporary") && s.settingsSaveStatus == .needsAttention)
    #expect(s.microphoneID == "newest queued" && s.layout(for: .overlay).size == 50)
    #expect(probe.openedCount == 1 && !FileManager.default.fileExists(atPath: f.file.path))

    let lifecycle = TetherLifecycle()
    lifecycle.director = f.director
    lifecycle.prompter = s
    let failed = try #require(lifecycle.prompterSettingsQuitRisk())
    #expect(failed.status == .needsAttention)
    #expect(failed.status.quitExplanation.contains("could not be confirmed saved"))
    let rejected = lifecycle.confirmCurrentUnsavedRisks(confirmTakeHistory: { _ in
        Issue.record("Unexpected take-history warning")
        return false
    }, confirmPrompterSettings: { $0 != .needsAttention })
    #expect(!rejected.allowed)

    let previousRevision = s.settingsWriteRevision
    s.microphoneID = "later live edit"
    #expect(s.settingsWritesAreIdleForTesting)
    try await f.drainSettings()
    #expect(s.settingsWriteRevision != previousRevision && s.microphoneID == "later live edit")
    #expect(s.settingsSaveStatus == .needsAttention && s.settingsProblem == warning)
    #expect(probe.openedCount == 1 && !probe.ranOnMainThread)
    #expect(!FileManager.default.fileExists(atPath: f.file.path))
}

@Test @MainActor func prompterQuitApprovalAppliesOnlyToTheCurrentRevision() async throws {
    let probe = PrompterWriteProbe(hold: [1])
    let f = try AsyncPrompterFixture(probe: probe)
    defer { f.cleanup() }
    let s = f.session
    let lifecycle = TetherLifecycle()
    lifecycle.director = f.director
    lifecycle.prompter = s
    let noRisk = lifecycle.confirmCurrentUnsavedRisks(confirmTakeHistory: { _ in
        Issue.record("Unexpected take-history warning")
        return false
    }, confirmPrompterSettings: { _ in
        Issue.record("Unexpected prompter warning")
        return false
    })
    #expect(noRisk.allowed && noRisk.approved.takeHistory == nil && noRisk.approved.prompterSettings == nil)

    s.microphoneID = "first"
    try await waitForPrompterFixture { probe.openedCount == 1 }
    let risk = try #require(lifecycle.prompterSettingsQuitRisk())
    #expect(risk.status == .saving && risk.revision == s.settingsWriteRevision)
    var prompts: [PrompterSession.SettingsSaveStatus] = []
    let rejected = lifecycle.confirmCurrentUnsavedRisks(confirmTakeHistory: { _ in false },
                                                         confirmPrompterSettings: { prompts.append($0); return false })
    #expect(!rejected.allowed && prompts == [.saving])
    let accepted = lifecycle.confirmCurrentUnsavedRisks(confirmTakeHistory: { _ in false },
                                                         confirmPrompterSettings: { _ in true })
    #expect(accepted.allowed && accepted.approved.prompterSettings == risk)
    let unchanged = lifecycle.confirmCurrentUnsavedRisks(startingWith: accepted.approved,
        confirmTakeHistory: { _ in Issue.record("Unexpected history prompt"); return false },
        confirmPrompterSettings: { _ in Issue.record("Unchanged risk prompted twice"); return false })
    #expect(unchanged.allowed)

    s.microphoneID = "changed after approval"
    var confirmations: [PrompterSession.SettingsSaveStatus] = []
    let changed = lifecycle.confirmCurrentUnsavedRisks(startingWith: accepted.approved,
        confirmTakeHistory: { _ in Issue.record("Unexpected history prompt"); return false },
        confirmPrompterSettings: { status in
            confirmations.append(status)
            if confirmations.count == 1 { s.microphoneID = "changed while alert was open" }
            return true
        })
    let current = try #require(lifecycle.prompterSettingsQuitRisk())
    #expect(changed.allowed && confirmations == [.saving, .saving])
    #expect(changed.approved.prompterSettings == current && current.revision != risk.revision)
    try await f.drainSettings()
    #expect(lifecycle.prompterSettingsQuitRisk() == nil)
    let drained = lifecycle.confirmCurrentUnsavedRisks(startingWith: changed.approved,
        confirmTakeHistory: { _ in Issue.record("Unexpected history prompt"); return false },
        confirmPrompterSettings: { _ in Issue.record("Drained settings prompted"); return false })
    #expect(drained.allowed && drained.approved.prompterSettings == nil)
}

@Test @MainActor func quitRechecksPrompterWhenHistoryConfirmationChangesItsApprovedRevision() async throws {
    let probe = PrompterWriteProbe(hold: [1])
    let f = try AsyncPrompterFixture(probe: probe)
    defer { f.cleanup() }
    let lifecycle = TetherLifecycle()
    lifecycle.director = f.director
    lifecycle.prompter = f.session
    var history = syntheticHistoryRecord(f)
    failSyntheticHistory(f, history)
    f.session.microphoneID = "approved input"
    try await waitForPrompterFixture { probe.openedCount == 1 }
    let initial = lifecycle.confirmCurrentUnsavedRisks(confirmTakeHistory: { _ in true },
                                                        confirmPrompterSettings: { _ in true })
    #expect(initial.allowed && initial.approved.takeHistory != nil && initial.approved.prompterSettings != nil)

    history.review = "new history revision"
    failSyntheticHistory(f, history)
    var historyPrompts = 0, prompterPrompts = 0
    let denied = lifecycle.confirmCurrentUnsavedRisks(startingWith: initial.approved,
        confirmTakeHistory: { status in
            historyPrompts += 1
            #expect(status == .needsAttention)
            f.session.microphoneID = "changed during history alert"
            return true
        }, confirmPrompterSettings: { status in
            prompterPrompts += 1
            #expect(status == .saving)
            return false
        })
    #expect(!denied.allowed && historyPrompts == 1 && prompterPrompts == 1)
    #expect(lifecycle.prompterSettingsQuitRisk() != initial.approved.prompterSettings)
    #expect(denied.approved.prompterSettings != lifecycle.prompterSettingsQuitRisk())
    try await f.drainSettings()
}

@Test @MainActor func quitRechecksHistoryWhenPrompterConfirmationChangesItsApprovedRevision() async throws {
    let probe = PrompterWriteProbe(hold: [1])
    let f = try AsyncPrompterFixture(probe: probe)
    defer { f.cleanup() }
    let lifecycle = TetherLifecycle()
    lifecycle.director = f.director
    lifecycle.prompter = f.session
    var history = syntheticHistoryRecord(f)
    failSyntheticHistory(f, history)
    f.session.microphoneID = "approved input"
    try await waitForPrompterFixture { probe.openedCount == 1 }
    let initial = lifecycle.confirmCurrentUnsavedRisks(confirmTakeHistory: { _ in true },
                                                        confirmPrompterSettings: { _ in true })
    #expect(initial.allowed && initial.approved.takeHistory != nil && initial.approved.prompterSettings != nil)

    f.session.microphoneID = "requires new confirmation"
    var historyPrompts = 0, prompterPrompts = 0
    let denied = lifecycle.confirmCurrentUnsavedRisks(startingWith: initial.approved,
        confirmTakeHistory: { status in
            historyPrompts += 1
            #expect(status == .needsAttention)
            return false
        }, confirmPrompterSettings: { status in
            prompterPrompts += 1
            #expect(status == .saving)
            history.review = "changed during prompter alert"
            failSyntheticHistory(f, history)
            return true
        })
    #expect(!denied.allowed && historyPrompts == 1 && prompterPrompts == 1)
    #expect(lifecycle.takeHistoryQuitRisk() != initial.approved.takeHistory)
    #expect(denied.approved.takeHistory != lifecycle.takeHistoryQuitRisk())
    try await f.drainSettings()
}

@Test @MainActor func heldPrompterSettingsWriteDoesNotBlockSyntheticRecorderStartOrStop() async throws {
    let probe = PrompterWriteProbe(hold: [1])
    let f = try AsyncPrompterFixture(probe: probe)
    defer { f.cleanup() }
    try await f.connectSyntheticRecorder()
    let d = f.director
    f.session.microphoneID = "held while recording"
    try await waitForPrompterFixture { probe.openedCount == 1 }

    d.toggleRecord()
    try await waitForPrompterFixture { f.recorder.starts == 1 && d.manualTake != nil && d.busy == nil }
    let take = try #require(d.manualTake?.record.id)
    #expect(f.recorder.rolling && f.session.settingsSaveStatus == .saving)
    d.toggleRecord()
    try await waitForPrompterFixture { f.recorder.stops == 1 && d.manualTake == nil && !d.recorderBusy }
    #expect(!f.recorder.rolling && probe.openedCount == 1 && !f.session.settingsWritesAreIdleForTesting)
    #expect(d.historyStore.attempts.first { $0.id == take }?.outcome == .stopped)
    #expect(!FileManager.default.fileExists(atPath: f.file.path))

    try await f.drainSettings()
    #expect(try f.savedMicrophone() == "held while recording")
    #expect(f.session.settingsSaveStatus == nil && !probe.ranOnMainThread)
    d.observationMonitor?.cancel()
    f.camera.shutdown()
    try await waitForPrompterFixture { f.camera.tether.phase == .idle && d.historyStore.isIdleForTests }
    await d.historyStore.waitForWrites()
}
