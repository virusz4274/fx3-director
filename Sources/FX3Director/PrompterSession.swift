import Combine
import Foundation
import StudioCore

/// Only the current reading material is sent to a browser. No director state, file names or audio.
struct PrompterFrame: Codable, Equatable, Sendable {
    let id: String
    let words: [String]
    let index: Int
    let kind: String
    let next: String
    let size: Double
    let mirrored: Bool
    let paused: Bool
    var guideIndex: Int? = nil
    var scrollDuration: Double? = nil
}

enum PrompterDestination: String, Codable {
    case window = "Reader window"
    case overlay = "Camera overlay"
    case browser = "Browser"
}

struct PrompterLayout: Codable, Equatable {
    var size: Double = 38
    var mirrored = false
}

private struct PrompterSettings: Codable, Equatable {
    var layouts: [String: PrompterLayout] = [:]
    var presets: [String: PrompterLayout] = [:]
    var microphoneID = ""
    // Optional so earlier archives keep their layouts, input and presets.
    var display: PrompterDestination?
    var followsVoice: Bool?
    var intelligence: String?

    static func validPresetName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 60 && !name.contains(where: \.isNewline)
            && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var valid: Bool {
        layouts.keys.allSatisfy { PrompterDestination(rawValue: $0) != nil }
            && presets.keys.allSatisfy(Self.validPresetName)
            && (Array(layouts.values) + Array(presets.values)).allSatisfy { (24...64).contains($0.size) }
    }
}

/// A reader follows either a separate draft or the selected shot. Both share
/// one destination for the entire session. Neither controls the recorder.
@MainActor final class PrompterSession: ObservableObject {
    private weak var director: Director?
    private let directory: URL?
    private var file: StudioStorage.ArchiveFile?
    private var settings = PrompterSettings()
    private var playback: PrompterPlayback?
    private var currentShot: Shot?
    private var takeStart: Date?
    private var instance = UUID()
    private var pacing: Task<Void, Never>?
    private let waitForWord: @MainActor () async throws -> Void
    private var lastConnection: AnyCancellable?
    private var installation: AnyCancellable?
    private var demo = false
    private(set) var hasPlayed = false

    let speech: PrompterSpeech
    let web: PrompterWeb
    let models: PrompterModels
    let hybrid: PrompterHybrid
    // A window can leave Prompter and come back to the same editor. Never
    // persist its text or infer permission to open a mic or browser on launch.
    @Published var useDraft: Bool?
    @Published var draft = "" { didSet { problem = nil } }
    @Published private(set) var setup: PrompterDestination?
    @Published private(set) var destination: PrompterDestination?
    @Published private(set) var frame: PrompterFrame?
    @Published private(set) var problem: String?
    @Published private(set) var settingsProblem: String?
    @Published private(set) var testing = false
    @Published private(set) var followsVoice = false
    @Published private(set) var followsShots = false
    @Published private(set) var needsMicChoice = false

    var active: Bool { destination != nil }
    var localOnly: Bool { demo || StudioStorage.offline }
    var display: PrompterDestination { destination ?? setup ?? settings.display ?? .overlay }
    var section: Int { (playback?.section ?? 0) + 1 }
    var count: Int { playback?.sectionCount ?? 0 }
    var intelligence: PrompterIntelligence {
        settings.intelligence.flatMap(PrompterIntelligence.init(rawValue:)) ?? .regular
    }
    var canChangeIntelligence: Bool { !localOnly && playback?.paused != false && !testing }
    var presetNames: [String] { settings.presets.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending } }

    init(director: Director, directory: URL?, speech: PrompterSpeech? = nil, web: PrompterWeb? = nil,
         hybrid: PrompterHybrid? = nil,
         waitForWord: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for: .milliseconds(460)) }) {
        self.director = director
        self.waitForWord = waitForWord
        self.directory = directory
        self.speech = speech ?? PrompterSpeech()
        self.web = web ?? PrompterWeb()
        models = PrompterModels(directory: directory)
        self.hybrid = hybrid ?? PrompterHybrid()
        restore()
        self.hybrid.onChoice = { [weak self] answer, request in
            guard let self, followsVoice, playback?.paused == false, !testing else { return }
            move { _ = $0.applyHybrid(answer, for: request) }
        }
        installation = models.$downloading.dropFirst().sink { [weak self] model in
            guard let self, model == nil, canChangeIntelligence, intelligence.isGemma,
                  models.installedURL(for: intelligence) != nil else { return }
            prepareHybrid()
        }
        self.speech.onTranscript = { [weak self] text in self?.transcript(text) }
        self.speech.onFailure = { [weak self] message in self?.micFailure(message) }
        lastConnection = self.web.$connected.removeDuplicates().sink { [weak self] connected in
            guard let self, !connected, destination == .browser, playback?.paused == false else { return }
            pause()
            problem = "Display disconnected. Reconnect and press Resume when ready."
        }
    }

    private func restore() {
        settings = PrompterSettings()
        file = nil
        settingsProblem = nil
        followsVoice = false
        needsMicChoice = false
        guard !demo, let directory else { return }
        let archive = StudioStorage.ArchiveFile(directory.appendingPathComponent("prompter.v1.json"))
        do {
            if let stored = try archive.load(PrompterSettings.self) {
                guard stored.valid else { throw CameraError("Invalid prompter settings.") }
                settings = stored
                followsVoice = !localOnly && stored.followsVoice == true
            }
            file = archive
        } catch {
            settingsProblem = "Saved prompter settings could not be read. Changes stay in this session."
        }
    }

    private func save() {
        objectWillChange.send()
        guard let file else { return }
        do { try file.save(settings) }
        catch {
            self.file = nil
            settingsProblem = "Prompter changes are temporary. " + error.localizedDescription
        }
    }

    func setDemo(_ enabled: Bool) {
        guard demo != enabled else { return }
        end(resumeDirector: !enabled)
        if enabled { models.cancel() }
        demo = enabled
        restore()
        objectWillChange.send()
    }

    func chooseIntelligence(_ choice: PrompterIntelligence) {
        guard canChangeIntelligence, intelligence != choice else { return }
        playback?.resetHybrid()
        hybrid.stop()
        settings.intelligence = choice.rawValue
        save()
        prepareHybrid()
    }

    func deleteModel(_ choice: PrompterIntelligence) {
        guard canChangeIntelligence, choice.isGemma, models.downloading == nil,
              models.hasFile(for: choice) else { return }
        if intelligence == choice { chooseIntelligence(.regular) }
        models.delete(choice)
    }

    private func prepareHybrid() {
        guard active, followsVoice, !localOnly, intelligence != .regular else {
            hybrid.stop()
            return
        }
        hybrid.prepare(intelligence, models: models)
    }

    func layout(for display: PrompterDestination) -> PrompterLayout {
        settings.layouts[display.rawValue] ?? PrompterLayout(size: display == .overlay ? 30 : 38)
    }

    var layout: PrompterLayout {
        get { layout(for: display) }
        set {
            guard newValue != layout, (24...64).contains(newValue.size) else { return }
            settings.layouts[display.rawValue] = newValue
            save()
            publish()
        }
    }

    var microphoneID: String {
        get { settings.microphoneID }
        set {
            guard newValue != microphoneID, !testing, playback?.paused != false else { return }
            settings.microphoneID = newValue
            if needsMicChoice {
                needsMicChoice = false
                followsVoice = settings.followsVoice == true && !localOnly
            }
            problem = nil
            save()
        }
    }

    func savePreset(_ raw: String, replacing: Bool = false) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard PrompterSettings.validPresetName(name) else {
            problem = "Use a name of 1 to 60 characters."
            return
        }
        guard replacing == (settings.presets[name] != nil) else {
            problem = "That name already exists. Choose Update Preset to replace it."
            return
        }
        settings.presets[name] = layout
        problem = nil
        save()
    }

    func usePreset(_ name: String) {
        if let saved = settings.presets[name] { layout = saved }
    }

    func removePreset(_ name: String) {
        settings.presets.removeValue(forKey: name)
        save()
    }

    func choose(_ choice: PrompterDestination?) {
        guard !active else { return }
        stopTest()
        setup = choice
        problem = nil
        if let choice, settings.display != choice, !(localOnly && choice == .browser) {
            settings.display = choice
            save()
        }
    }

    func start() { begin(shots: false) }
    func startShots() { begin(shots: true) }

    private func begin(shots: Bool) {
        guard !active else { return }
        let target = display
        guard target != .browser || !localOnly else {
            problem = "Leave demo to open a page on your local network."
            return
        }
        if shots {
            guard director?.shot != nil else {
                problem = "Select a shot in Director or paste a separate script."
                return
            }
        } else {
            do { playback = try PrompterPlayback(text: draft) }
            catch { problem = error.localizedDescription; return }
        }
        stopTest()
        instance = UUID()
        problem = nil
        setup = target
        destination = target
        followsShots = shots
        prepareHybrid()
        director?.setPrompting(true)
        if target == .browser { web.start() }
        if shots { syncShot() } else { publish() }
    }

    /// Called from the root window even when the inspector is hidden. Take
    /// counts and review badges alone must not rewind a rehearsal.
    func syncShot() {
        guard followsShots, active, let director else { return }
        let shot = director.shot
        let start = director.shotScrollStart
        let changed = shot?.id != currentShot?.id || shot?.line != currentShot?.line ||
            shot?.seconds != currentShot?.seconds
        guard changed || start != takeStart else { return }
        let starting = start != nil && start != takeStart
        stopFollowing()
        currentShot = shot
        takeStart = start
        hasPlayed = false
        instance = UUID()
        playback = shot.flatMap { PrompterPlayback(shotLine: $0.line) }
        publish()
        if starting, playback != nil, !needsMicChoice { play() }
    }

    func end(resumeDirector: Bool = true) {
        let hadMic = active || testing
        hybrid.stop()
        pacing?.cancel()
        pacing = nil
        if destination == .browser { web.stop() }
        speech.stop()
        testing = false
        hasPlayed = false
        currentShot = nil
        takeStart = nil
        followsShots = false
        playback = nil
        frame = nil
        destination = nil
        setup = nil
        problem = nil
        if hadMic { director?.setPrompting(false, resume: resumeDirector) }
        // Closing the inspector may already have ended a test and queued a
        // listener restart. Cancel that restart when Studio itself closes.
        else if !resumeDirector { director?.listening = false }
    }

    private func publish() {
        guard active else { return }
        let value: PrompterFrame
        if let p = playback {
            value = PrompterFrame(id: instance.uuidString + "-\(p.section)-\(p.kind)", words: p.words,
                                 index: p.index, kind: p.kind, next: p.nextText,
                                 size: layout.size, mirrored: layout.mirrored, paused: p.paused,
                                 guideIndex: p.guideIndex == p.index ? nil : p.guideIndex,
                                 scrollDuration: p.scrollDuration)
        } else {
            value = PrompterFrame(id: instance.uuidString, words: [], index: 0, kind: "silent",
                                  next: "", size: layout.size, mirrored: layout.mirrored, paused: true)
        }
        if frame == value { return }
        frame = value
        if destination == .browser { web.publish(value) }
    }

    func followVoice(_ enabled: Bool) {
        guard playback?.paused != false, !enabled || !localOnly else { return }
        stopTest()
        followsVoice = enabled
        needsMicChoice = false
        problem = nil
        if settings.followsVoice != enabled {
            settings.followsVoice = enabled
            save()
        }
        prepareHybrid()
    }

    func testMic() {
        guard !testing, !localOnly, playback?.paused != false else { return }
        problem = nil
        director?.setPrompting(true)
        testing = true
        speech.start(deviceID: microphoneID, testing: true)
    }

    func stopTest() {
        guard testing else { return }
        testing = false
        speech.stop()
        if !active { director?.setPrompting(false) }
    }

    private func micFailure(_ message: String) {
        if testing { stopTest() } else if active { pause() }
        needsMicChoice = needsMicChoice || followsVoice
        followsVoice = false
        hybrid.stop()
        problem = message
    }

    func play() {
        guard playback?.paused == true, playback?.kind != "end",
              !needsMicChoice, destination != .browser || web.connected else { return }
        stopTest()
        problem = nil
        playback?.play()
        hasPlayed = true
        publish()
        guard playback?.paused == false else { return }
        if followsVoice && !localOnly {
            prepareHybrid()
            speech.start(deviceID: microphoneID, testing: false, hints: playback?.speechHints ?? [])
        } else {
            startPacing()
        }
    }

    // A cue has no timer. Give the first word after Next or a seek a full interval.
    private func startPacing() {
        pacing?.cancel()
        pacing = nil
        guard playback?.kind == "script" else { return }
        if let currentShot, let p = playback {
            // Space the words over the shot, excluding the recorder's tail.
            // Deadlines prevent accumulated drift. Keep the last word visible.
            let perWord = currentShot.duration / Double(p.words.count)
            let remaining = p.words.count - p.index
            let origin = ContinuousClock.now
            pacing = Task { [weak self] in
                for offset in 1...remaining {
                    do { try await Task.sleep(until: origin.advanced(by: .seconds(perWord * Double(offset))),
                                              clock: .continuous) }
                    catch { return }
                    guard !Task.isCancelled, let self, playback?.paused == false else { return }
                    if offset == remaining { pause() }
                    else { move { $0.step(1) } }
                }
            }
            return
        }
        pacing = Task { [weak self, waitForWord] in
            while !Task.isCancelled, self?.playback?.kind == "script" {
                do { try await waitForWord() } catch { return }
                guard !Task.isCancelled, self?.playback?.paused == false else { return }
                self?.move { $0.step(1) }
            }
        }
    }

    func pause() {
        playback?.pause()
        stopFollowing()
        publish()
    }

    private func stopFollowing() {
        pacing?.cancel()
        pacing = nil
        hybrid.reset()
        playback?.resetHybrid()
        if !testing { speech.stop() }
    }

    private func transcript(_ result: PrompterTranscript) {
        guard followsVoice, !testing, playback?.paused == false else { return }
        if result == .interrupted {
            hybrid.reset()
            move { $0.hear(""); $0.resetHybrid() }
        } else if hybrid.state == .ready {
            var request: PrompterMatchRequest?
            move { request = $0.hearHybrid(result.text, isFinal: result.isFinal) }
            if let request, playback?.paused == false { hybrid.submit(request) }
        } else {
            move {
                $0.hear(result.text)
                if result.isFinal && !result.text.isEmpty { $0.hear("") }
            }
        }
    }

    private func move(manual: Bool = false, _ change: (inout PrompterPlayback) -> Void) {
        guard var state = playback else { return }
        if manual {
            hybrid.reset()
            state.resetHybrid()
        }
        change(&state)
        let moved = state.section != playback?.section || state.index != playback?.index
        playback = state
        if state.paused { stopFollowing() }
        else if manual && moved {
            if followsVoice { speech.resetTranscript() }
            else { startPacing() }
        }
        publish()
    }

    func next() { move(manual: true) { $0.next() } }
    func previous() { move(manual: true) { $0.previous() } }
    func restart() {
        hasPlayed = false
        problem = nil
        move(manual: true) { $0.restart() }
    }
    func step(_ delta: Int) {
        guard delta != 0, playback?.kind == "script" else { return }
        move(manual: true) { $0.step(delta) }
    }
}
