import Foundation
import Network
import Testing
@testable import FX3Director

@MainActor struct LinkedPrompterTests {
    private func directorWithShots() throws -> Director {
        let frames = FrameStore()
        let camera = Camera(frames: frames, simulatedOnly: true)
        camera.wantsLiveView = false
        let director = Director(camera: camera, frames: frames)
        let shots = try JSONDecoder().decode([Shot].self, from: Data("""
            [{"title":"Opening","line":"Welcome to the studio","framing":"","light":"","seconds":5},
             {"title":"Cutaway","line":"  ","framing":"","light":"","seconds":3},
             {"title":"Closing","line":"Thank you","framing":"","light":"","seconds":4}]
            """.utf8))
        director.script = Script(title: "Demo", look: "", shots: shots)
        return director
    }

    @Test func existingSettingsGainDisplayAndVoiceChoicesWithoutStartingDevices() async throws {
        let directory = TestScratch.parent.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var sessions: [PrompterSession] = []
        defer {
            if sessions.allSatisfy(\.settingsWritesAreIdleForTesting) {
                try? FileManager.default.removeItem(at: directory)
            }
        }
        let file = directory.appendingPathComponent("prompter.v1.json")
        let old = #"{"layouts":{"Browser":{"size":44,"mirrored":true}},"presets":{},"microphoneID":"USB"}"#
        try Data(old.utf8).write(to: file)
        let d = try directorWithShots()
        func open() -> PrompterSession {
            let web = PrompterWeb(address: { Issue.record("Unexpected browser startup"); return nil })
            let mic = PrompterSpeech { _, _, _ in throw PrompterSpeechError("Unexpected mic startup") }
            return PrompterSession(director: d, directory: directory, speech: mic, web: web)
        }
        let first = open()
        sessions.append(first)
        #expect(first.display == .overlay && !first.followsVoice && first.settingsProblem == nil)
        first.choose(.browser)
        first.followVoice(true)
        await first.waitForSettingsWrites()
        let next = open()
        sessions.append(next)
        #expect(next.display == .browser && next.followsVoice && next.microphoneID == "USB")
        #expect(next.setup == nil && !next.active && !next.speech.active && !d.prompting)
        next.setDemo(true)
        next.choose(.window)
        #expect(!next.followsVoice)
        next.setDemo(false)
        #expect(next.display == .browser && next.followsVoice && !next.active)
        next.choose(.browser)
        #expect(next.layout == PrompterLayout(size: 44, mirrored: true))
        next.followVoice(false)
        await next.waitForSettingsWrites()
        #expect(!open().followsVoice)
    }

    @Test func shotChangesClearSilentFramesAndLeaveTheDraftAlone() throws {
        let d = try directorWithShots()
        let s = PrompterSession(director: d, directory: nil)
        defer { s.end() }
        s.draft = "Independent draft"
        s.choose(.window)
        s.startShots()
        #expect(s.followsShots && s.frame?.words == ["Welcome", "to", "the", "studio"])
        s.step(1)
        d.script?.shots[0].good = true
        s.syncShot()
        #expect(s.frame?.index == 1)
        d.shotIndex = 1
        s.syncShot()
        let silent = try #require(s.frame)
        #expect(silent.kind == "silent" && silent.words.isEmpty && silent.next.isEmpty && silent.paused)
        d.shotIndex = 2
        s.syncShot()
        #expect(s.destination == .window && s.frame?.words == ["Thank", "you"] && s.frame?.index == 0)
        s.end()
        s.choose(.window)
        s.start()
        d.shotIndex = 0
        s.syncShot()
        #expect(!s.followsShots && s.frame?.words == ["Independent", "draft"])
    }

    @Test func retakesStartAtTheFirstWordAndPauseSurvivesRefresh() async throws {
        let d = try directorWithShots()
        d.camera.startDemo()
        let s = PrompterSession(director: d, directory: nil)
        defer { s.end() }
        s.choose(.overlay)
        s.startShots()
        for _ in 0..<2 {
            d.countdown = 3
            s.syncShot()
            #expect(s.frame?.paused == true)
            d.countdown = nil
            try await d.camera.startRecording()
            s.syncShot()
            #expect(s.frame?.paused == false && s.frame?.index == 0)
            s.pause()
            s.step(2)
            s.syncShot()
            #expect(d.camera.recording && s.frame?.paused == true && s.frame?.index == 2)
            try await d.camera.stopRecording()
            s.syncShot()
            #expect(s.active && s.frame?.paused == true && s.frame?.index == 0)
        }
        await d.camera.finish()
    }

    @Test func switchingInputWhilePausedKeepsTheShotAndPosition() throws {
        let d = try directorWithShots()
        let speech = PrompterSpeech { _, _, _ in throw PrompterSpeechError("Simulated input") }
        let s = PrompterSession(director: d, directory: nil, speech: speech)
        defer { s.end() }
        s.choose(.window)
        s.microphoneID = "First"
        s.followVoice(true)
        s.startShots()
        s.play()
        speech.onTranscript?(.init("Welcome to the"))
        s.microphoneID = "Second"
        #expect(s.microphoneID == "First" && s.frame?.index == 2)
        s.pause()
        let held = s.frame
        s.microphoneID = "Second"
        #expect(s.microphoneID == "Second" && s.frame == held && !speech.active)
        #expect(s.destination == .window && s.followsShots && s.followsVoice)
    }

    @Test func losingVoiceDuringATakeWaitsForAnInputOrTimerAndLeavesRecordingAlone() async throws {
        let d = try directorWithShots()
        d.camera.startDemo()
        let speech = PrompterSpeech { _, _, _ in throw PrompterSpeechError("Input disconnected") }
        let s = PrompterSession(director: d, directory: nil, speech: speech)
        defer { s.end() }
        s.choose(.overlay)
        s.microphoneID = "USB"
        s.followVoice(true)
        s.startShots()
        try await d.camera.startRecording()
        s.syncShot()
        speech.onTranscript?(.init("Welcome to"))
        for _ in 0..<100 where speech.active { try await Task.sleep(for: .milliseconds(10)) }
        #expect(s.needsMicChoice && s.frame?.paused == true && s.frame?.index == 1)
        s.testMic()
        for _ in 0..<100 where speech.active { try await Task.sleep(for: .milliseconds(10)) }
        s.play()
        #expect(s.needsMicChoice && s.frame?.paused == true && d.camera.recording)
        s.microphoneID = "Built-in"
        #expect(s.followsVoice && !s.needsMicChoice && s.frame?.index == 1)
        s.play()
        for _ in 0..<100 where speech.active { try await Task.sleep(for: .milliseconds(10)) }
        #expect(s.needsMicChoice)
        s.followVoice(false)
        s.play()
        #expect(!s.needsMicChoice && !speech.active && s.frame?.paused == false)
        #expect(s.frame?.index == 1 && d.camera.recording)
        try await d.camera.stopRecording()
        s.syncShot()
        #expect(s.frame?.index == 0 && s.frame?.paused == true)
        await d.camera.finish()
    }

    @Test func oneBrowserConnectionFollowsTheShotListAndResumesInPlace() async throws {
        let d = try directorWithShots()
        let web = PrompterWeb(address: { .loopback })
        let s = PrompterSession(director: d, directory: nil, web: web)
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForResource = 8
        let client = URLSession(configuration: config)
        defer { s.end(); client.invalidateAndCancel() }
        s.draft = "Private draft"
        s.choose(.browser)
        s.startShots()
        for _ in 0..<150 where web.url == nil { try await Task.sleep(for: .milliseconds(20)) }
        let url = try #require(web.url)
        let (data, _) = try await client.data(from: url)
        let page = String(decoding: data, as: UTF8.self)
        let start = try #require(page.range(of: "new EventSource('"))
        let path = page[start.upperBound...].prefix { $0 != "'" }
        var request = URLRequest(url: url.appendingPathComponent(String(path)))
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let (stream, _) = try await client.bytes(for: request)
        var lines = stream.lines.makeAsyncIterator()
        func read() async throws -> PrompterFrame? {
            while let line = try await lines.next() {
                if line.hasPrefix("data: {") {
                    return try JSONDecoder().decode(PrompterFrame.self, from: Data(line.dropFirst(6).utf8))
                }
            }
            return nil
        }
        let first = try await read()
        #expect(first?.words.first == "Welcome")
        d.shotIndex = 1
        s.syncShot()
        let silent = try await read()
        #expect(silent?.kind == "silent" && silent?.words == [])
        d.shotIndex = 2
        s.syncShot()
        let last = try await read()
        #expect(last?.words == ["Thank", "you"] && web.url == url)
        s.play()
        s.step(1)
        stream.task.cancel()
        for _ in 0..<150 where web.connected { try await Task.sleep(for: .milliseconds(20)) }
        try #require(!web.connected && s.frame?.paused == true && s.frame?.index == 1)
        s.microphoneID = "New input"
        let (again, _) = try await client.bytes(for: request)
        lines = again.lines.makeAsyncIterator()
        let resumed = try await read()
        #expect(resumed == s.frame && s.draft == "Private draft" && web.url == url)
        s.end()
        again.task.cancel()
    }
}
