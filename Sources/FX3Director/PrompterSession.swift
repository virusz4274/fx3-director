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

enum PrompterDestination: String {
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

/// The session is independent of shots, take durations and the active recorder.
/// Only start() and end() may change its destination. A lost input never redirects output.
@MainActor final class PrompterSession: ObservableObject {
    private weak var director: Director?
    private let directory: URL?
    private var file: StudioStorage.ArchiveFile?
    private var settings = PrompterSettings()
    private var playback: PrompterPlayback?
    private var instance = UUID()
    private var pacing: Task<Void, Never>?
    private let waitForWord: @MainActor () async throws -> Void
    private var lastConnection: AnyCancellable?
    private var demo = false
    private(set) var hasPlayed = false

    let speech: PrompterSpeech
    let web: PrompterWeb
    @Published var draft = "" { didSet { problem = nil } }
    @Published private(set) var setup: PrompterDestination?
    @Published private(set) var destination: PrompterDestination?
    @Published private(set) var frame: PrompterFrame?
    @Published private(set) var problem: String?
    @Published private(set) var settingsProblem: String?
    @Published private(set) var testing = false
    @Published private(set) var followsVoice = false

    var active: Bool { destination != nil }
    var localOnly: Bool { demo || StudioStorage.offline }
    var section: Int { (playback?.section ?? 0) + 1 }
    var count: Int { playback?.sectionCount ?? 0 }
    var presetNames: [String] { settings.presets.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending } }

    init(director: Director, directory: URL?, speech: PrompterSpeech? = nil, web: PrompterWeb? = nil,
         waitForWord: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for: .milliseconds(460)) }) {
        self.director = director
        self.waitForWord = waitForWord
        self.directory = directory
        self.speech = speech ?? PrompterSpeech()
        self.web = web ?? PrompterWeb()
        restore()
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
        guard !demo, let directory else { return }
        let archive = StudioStorage.ArchiveFile(directory.appendingPathComponent("prompter.v1.json"))
        do {
            if let stored = try archive.load(PrompterSettings.self) {
                guard stored.valid else { throw CameraError("Invalid prompter settings.") }
                settings = stored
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
        demo = enabled
        if enabled { followsVoice = false }
        restore()
        objectWillChange.send()
    }

    var layout: PrompterLayout {
        get {
            guard let setup else { return PrompterLayout() }
            return settings.layouts[setup.rawValue] ?? PrompterLayout(size: setup == .overlay ? 30 : 38)
        }
        set {
            guard let setup, newValue != layout, (24...64).contains(newValue.size) else { return }
            settings.layouts[setup.rawValue] = newValue
            save()
            publish()
        }
    }

    var microphoneID: String {
        get { settings.microphoneID }
        set {
            guard newValue != microphoneID, !testing, playback?.paused != false else { return }
            settings.microphoneID = newValue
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
    }

    func start() {
        guard !active, let setup else { return }
        guard setup != .browser || !localOnly else {
            problem = "Leave demo to open a page on your local network."
            return
        }
        stopTest()
        do {
            playback = try PrompterPlayback(text: draft)
        } catch {
            problem = error.localizedDescription
            return
        }
        instance = UUID()
        problem = nil
        destination = setup
        director?.setPrompting(true)
        if setup == .browser { web.start() }
        publish()
    }

    func end(resumeDirector: Bool = true) {
        let hadMic = active || testing
        pacing?.cancel()
        pacing = nil
        if destination == .browser { web.stop() }
        speech.stop()
        testing = false
        hasPlayed = false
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
        guard let p = playback else { return }
        let value = PrompterFrame(id: instance.uuidString + "-\(p.section)-\(p.kind)", words: p.words,
                                  index: p.index, kind: p.kind, next: p.nextText,
                                  size: layout.size, mirrored: layout.mirrored, paused: p.paused,
                                  guideIndex: p.guideIndex == p.index ? nil : p.guideIndex,
                                  scrollDuration: p.scrollDuration)
        if frame == value { return }
        frame = value
        if destination == .browser { web.publish(value) }
    }

    func followVoice(_ enabled: Bool) {
        guard playback?.paused != false, !enabled || !localOnly else { return }
        stopTest()
        followsVoice = enabled
        problem = nil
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
        followsVoice = false
        problem = message
    }

    func play() {
        guard playback?.paused == true, playback?.kind != "end",
              destination != .browser || web.connected else { return }
        stopTest()
        problem = nil
        playback?.play()
        hasPlayed = true
        publish()
        guard playback?.paused == false else { return }
        if followsVoice && !localOnly {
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
        if !testing { speech.stop() }
    }

    private func transcript(_ text: String) {
        guard followsVoice, !testing, playback?.paused == false else { return }
        move { $0.hear(text) }
    }

    private func move(manual: Bool = false, _ change: (inout PrompterPlayback) -> Void) {
        guard var state = playback else { return }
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
