import Foundation
import Network
import Testing
@testable import FX3Director

@MainActor struct PrompterSessionTests {
    private let suite = "PrompterTests.\(UUID())"
    private let directory = TestScratch.parent.appendingPathComponent(UUID().uuidString)
    private var file: URL { directory.appendingPathComponent("prompter.v1.json") }

    private func makeDirector() -> Director {
        let frames = FrameStore()
        let camera = Camera(frames: frames, simulatedOnly: true)
        camera.wantsLiveView = false
        return Director(camera: camera, frames: frames, defaults: UserDefaults(suiteName: suite)!, directory: directory)
    }

    private func clean() {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    @Test func oneDestinationThroughPauseEndAndRestart() throws {
        defer { clean() }
        let director = makeDirector()
        let s = PrompterSession(director: director, directory: nil)
        let draft = "One two three.\n[PAUSE]\nFour five."
        s.choose(.window)
        s.draft = "[CUE]"
        s.start()
        #expect(!s.active && !director.prompting && s.problem != nil)
        s.draft = draft
        s.start()
        #expect(s.destination == .window && s.frame?.paused == true)
        #expect(director.prompting && director.listener.deaf())
        let notes = director.notes.count
        let started = Date()
        director.takeSince = started
        director.heard("Director")
        #expect(director.notes.count == notes)
        s.play()
        s.choose(.browser)
        s.next()
        #expect(s.frame?.kind == "pause" && s.frame?.paused == true)
        s.next()
        #expect(s.section == 2)
        s.choose(.overlay)
        s.play()
        #expect(s.section == 3 && s.frame?.paused == false)
        s.pause()
        s.choose(nil)
        s.step(1)
        let last = try #require(s.frame)
        #expect(last.index == 1)
        s.next()
        #expect(s.frame?.kind == "end" && s.frame?.id != last.id)
        s.restart()
        #expect(s.section == 1 && s.frame?.paused == true)
        #expect(s.setup == .window && s.destination == .window && s.web.url == nil)
        s.end()
        #expect(!s.active && s.setup == nil && s.draft == draft && !director.prompting)
        #expect(director.takeSince == started && director.script == nil)
        s.choose(.overlay)
        s.start()
        #expect(s.destination == .overlay)
        s.end()
    }

    @Test func restoresOnlyLayoutPresetsAndIndependentInput() async throws {
        let director = makeDirector()
        let s = PrompterSession(director: director, directory: directory)
        var sessions = [s]
        defer { if sessions.allSatisfy(\.settingsWritesAreIdleForTesting) { clean() } }
        s.choose(.window)
        s.layout = PrompterLayout(size: 48, mirrored: true)
        s.savePreset(" Glass ")
        s.layout.size = 34
        s.savePreset("Glass")
        #expect(s.problem != nil)
        s.microphoneID = "independent"
        s.draft = "Ephemeral"
        s.start()
        s.end()
        s.choose(.browser)
        s.layout.size = 28
        await s.waitForSettingsWrites()
        let next = PrompterSession(director: director, directory: directory)
        sessions.append(next)
        #expect(next.draft.isEmpty && next.setup == nil && !next.active && !next.speech.active)
        #expect(next.web.url == nil && next.microphoneID == "independent")
        #expect(next.presetNames == ["Glass"])
        next.choose(.browser)
        #expect(next.layout == PrompterLayout(size: 28, mirrored: false))
        next.choose(.window)
        #expect(next.layout == PrompterLayout(size: 34, mirrored: true))
        next.choose(.overlay)
        next.draft = "New"
        next.start()
        next.usePreset("Glass")
        #expect(next.frame?.size == 48 && next.frame?.mirrored == true)
        #expect(next.destination == .overlay && next.frame?.words == ["New"])
        next.end()
        await next.waitForSettingsWrites()
        #expect(try !String(contentsOf: file, encoding: .utf8).contains("Ephemeral"))
        // A previously loaded session must leave another window's changes alone.
        s.layout.size = 52
        await s.waitForSettingsWrites()
        #expect(s.settingsProblem != nil)
        let latest = PrompterSession(director: director, directory: directory)
        sessions.append(latest)
        latest.choose(.overlay)
        #expect(latest.layout == PrompterLayout(size: 48, mirrored: true))
        await latest.waitForSettingsWrites()
    }

    @Test func manualNavigationGivesEachScriptPositionAFullInterval() async throws {
        defer { clean() }
        let director = makeDirector()
        var intervals = 0
        let s = PrompterSession(director: director, directory: nil, waitForWord: {
            intervals += 1
            try await Task.sleep(for: .seconds(60))
        })
        defer { s.end() }
        s.choose(.overlay)
        s.draft = "[CUE]\nIntroduction\n[SCRIPT]\nHello\n[PAUSE]\nOne two three"
        s.start()
        s.play()
        // The cue waits for Next. It must not leave a ticking timer behind.
        try await Task.sleep(for: .milliseconds(20))
        #expect(intervals == 0)
        s.next()
        for _ in 0..<50 where intervals < 1 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(intervals == 1 && s.frame?.words == ["Hello"])
        s.next()
        #expect(s.frame?.kind == "pause" && s.frame?.paused == true)
        s.play()
        for _ in 0..<50 where intervals < 2 { try await Task.sleep(for: .milliseconds(5)) }
        s.step(1)
        for _ in 0..<50 where intervals < 3 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(intervals == 3 && s.frame?.index == 1)
    }

    @Test(arguments: [
        #"{"layouts":{"Camera overlay ":{"size":44,"mirrored":true}},"presets":{},"microphoneID":""}"#,
        #"{"layouts":{},"presets":{" Glass ":{"size":44,"mirrored":true}},"microphoneID":""}"#,
        #"{"layouts":{},"presets":{"Glass\nLarge":{"size":44,"mirrored":true}},"microphoneID":""}"#
    ])
    func invalidLayoutNamesDoNotReplaceSavedSettings(_ json: String) throws {
        defer { clean() }
        let director = makeDirector()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let original = Data(json.utf8)
        try original.write(to: file)
        let s = PrompterSession(director: director, directory: directory)
        s.choose(.overlay)
        #expect(s.settingsProblem != nil)
        s.layout.size = 52
        s.savePreset("Large")
        #expect(try Data(contentsOf: file) == original)
    }

    @Test func unreadableSettingsStayUntouched() throws {
        defer { clean() }
        let director = makeDirector()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let invalid = Data("bad archive".utf8)
        try invalid.write(to: file)
        let s = PrompterSession(director: director, directory: directory)
        let lifecycle = TetherLifecycle()
        lifecycle.prompter = s
        #expect(s.settingsProblem != nil && lifecycle.prompterSettingsQuitRisk() == nil)
        s.choose(.window)
        s.layout.size = 52
        let unsaved = try #require(lifecycle.prompterSettingsQuitRisk())
        #expect(unsaved.status == .needsAttention)
        #expect(!lifecycle.mayQuitWithUnsavedPrompterSettings { _ in false })
        s.setDemo(true)
        s.choose(.overlay)
        s.layout.size = 36
        #expect(lifecycle.prompterSettingsQuitRisk() == unsaved)
        s.setDemo(false)
        #expect(s.layout.size == 52 && s.settingsProblem != nil)
        #expect(lifecycle.prompterSettingsQuitRisk() == unsaved)
        #expect(try Data(contentsOf: file) == invalid)
    }

    @Test func simulatedSpeechAndDeviceLossHoldReadingPosition() async throws {
        defer { clean() }
        let director = makeDirector()
        let mic = PrompterSpeech { id, testing, _ in
            #expect(id == "input")
            #expect(!testing)
            throw PrompterSpeechError("Input disconnected")
        }
        let s = PrompterSession(director: director, directory: nil, speech: mic)
        s.choose(.window)
        s.draft = "Open the window\n[CUE]\nTalking point\n[SCRIPT]\nClose the window and wait"
        s.followVoice(true)
        s.microphoneID = "input"
        s.testMic()
        #expect(s.testing && director.prompting)
        s.stopTest()
        #expect(!director.prompting && !mic.active)
        s.start()
        s.play()
        mic.onTranscript?(.init("Open the window"))
        #expect(s.frame?.kind == "cue")
        #expect(s.frame?.guideIndex == nil && s.frame?.scrollDuration == nil)
        mic.onTranscript?(.init("Open the window close the window"))
        #expect(s.frame?.kind == "script" && s.frame?.index == 2)
        #expect(s.frame?.guideIndex == 3 && s.frame?.scrollDuration != nil)
        for _ in 0..<100 where mic.active { try await Task.sleep(for: .milliseconds(10)) }
        #expect(s.frame?.paused == true && !s.followsVoice && director.prompting)
        #expect(s.frame?.guideIndex == nil && s.frame?.scrollDuration == nil)
        #expect(s.problem == "Input disconnected")
        mic.onTranscript?(.init("and wait"))
        #expect(s.frame?.index == 2)
        s.step(1)
        #expect(s.frame?.index == 3)
        s.end()
    }

    @Test func closingStudioAfterStoppingMicTestCancelsDirectorResume() {
        defer { clean() }
        let director = makeDirector()
        let speech = PrompterSpeech { _, _, _ in throw PrompterSpeechError("Simulated only") }
        let s = PrompterSession(director: director, directory: nil, speech: speech)
        s.testMic()
        director.listening = true
        defer { director.listening = false }
        // The inspector can disappear first. Close Studio synchronously before
        // the queued listener task can run or request microphone access.
        s.stopTest()
        #expect(!director.prompting && director.listening)
        s.end(resumeDirector: false)
        #expect(!director.listening && !director.listener.isOpen && !speech.active)
    }

    @Test func demoNeverSharesOrListens() {
        defer { clean() }
        let director = makeDirector()
        let s = PrompterSession(director: director, directory: nil)
        s.followVoice(true)
        s.setDemo(true)
        s.choose(.browser)
        s.draft = "Hold the line"
        s.start()
        #expect(!s.active && s.web.url == nil)
        s.choose(.overlay)
        s.followVoice(true)
        s.testMic()
        s.start()
        s.play()
        #expect(!s.followsVoice && !s.speech.active && !s.testing)
        s.end()
    }

    @Test func browserWaitsForConnectionAndHoldsOnLoss() async throws {
        defer { clean() }
        let director = makeDirector()
        let web = PrompterWeb(address: { .loopback })
        let s = PrompterSession(director: director, directory: nil, web: web)
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 5
        let client = URLSession(configuration: config)
        defer { s.end(); client.invalidateAndCancel() }
        s.choose(.browser)
        s.draft = "One two three four five"
        s.start()
        s.play()
        #expect(s.frame?.paused == true && !web.connected)
        for _ in 0..<150 where web.url == nil { try await Task.sleep(for: .milliseconds(20)) }
        let url = try #require(web.url)
        let (data, _) = try await client.data(from: url)
        let page = String(decoding: data, as: UTF8.self)
        let start = try #require(page.range(of: "new EventSource('"))
        let path = page[start.upperBound...].prefix { $0 != "'" }
        var request = URLRequest(url: url.appendingPathComponent(String(path)))
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let (stream, _) = try await client.bytes(for: request)
        s.play()
        s.step(2)
        #expect(s.frame?.paused == false)
        stream.task.cancel()
        for _ in 0..<150 where web.connected { try await Task.sleep(for: .milliseconds(20)) }
        try #require(!web.connected && s.frame?.paused == true)
        let held = s.frame
        s.choose(.window)
        let (again, _) = try await client.bytes(for: request)
        #expect(web.connected && s.destination == .browser && s.frame == held)
        s.end()
        #expect(web.url == nil && web.qrCode == nil && !web.connected && !director.prompting)
        again.task.cancel()
    }
}
