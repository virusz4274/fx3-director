import Foundation
import Testing
import StudioCore
@testable import FX3Director

@MainActor private final class DelayedMatcher: PrompterSemanticMatcher {
    var prepared = 0
    var stopped = 0
    var requests = [PrompterMatchRequest]()
    var reply: CheckedContinuation<Int, Error>?
    var failStart = false

    func prepare() async throws {
        prepared += 1
        if failStart { throw PrompterMatcherError.unavailable }
    }

    func match(_ request: PrompterMatchRequest) async throws -> Int {
        requests.append(request)
        return try await withCheckedThrowingContinuation { reply = $0 }
    }

    func answer(_ n: Int) {
        let continuation = reply
        reply = nil
        continuation?.resume(returning: n)
    }

    func stop() { stopped += 1 }
}

@MainActor struct PrompterHybridSessionTests {
    private let directory = TestScratch.parent.appendingPathComponent(UUID().uuidString)
    private let first = "Moving your main lamp"
    private let next = "Moving your main lamp nearer reduces harshness"

    private func reader(_ matcher: DelayedMatcher) -> PrompterSession {
        let frames = FrameStore()
        let camera = Camera(frames: frames, simulatedOnly: true)
        camera.wantsLiveView = false
        let director = Director(camera: camera, frames: frames, directory: directory)
        let mic = PrompterSpeech { _, _, _ in
            try await Task.sleep(for: .seconds(30))
            throw CancellationError()
        }
        let hybrid = PrompterHybrid { _,_ in matcher }
        let session = PrompterSession(director: director, directory: directory, speech: mic, hybrid: hybrid)
        session.draft = "Opening remarks. Bring the key light closer for softer shadows. Wrap up here."
        return session
    }

    private func waitFor(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !ready() && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(ready())
    }

    @Test func restoresChoiceWithoutStartingModelOrListening() async throws {
        let matcher = DelayedMatcher()
        let s = reader(matcher)
        var sessions = [s]
        defer {
            if sessions.allSatisfy(\.settingsWritesAreIdleForTesting) {
                try? FileManager.default.removeItem(at: directory)
            }
        }
        #expect(s.intelligence == .regular)
        s.followVoice(true)
        s.chooseIntelligence(.e4b)
        await s.waitForSettingsWrites()
        let restored = reader(matcher)
        sessions.append(restored)
        #expect(restored.intelligence == .e4b)
        #expect(restored.followsVoice && !restored.speech.active && matcher.prepared == 0)
        restored.start()
        try await waitFor { restored.hybrid.state == .ready }
        restored.play()
        restored.chooseIntelligence(.regular)
        #expect(restored.intelligence == .e4b)
        restored.pause()
        restored.chooseIntelligence(.apple)
        try await waitFor { restored.hybrid.state == .ready }
        #expect(restored.intelligence == .apple && matcher.prepared == 2 && matcher.stopped == 1)
        restored.end()
        #expect(matcher.stopped == 2)
        await restored.waitForSettingsWrites()
        let settings = directory.appendingPathComponent("prompter.v1.json")
        let saved = try String(contentsOf: settings, encoding: .utf8)
        try saved.replacingOccurrences(of: "apple", with: "future").write(to: settings, atomically: true, encoding: .utf8)
        let migrated = reader(matcher)
        #expect(migrated.intelligence == .regular && migrated.followsVoice && migrated.settingsProblem == nil)
    }

    @Test func confirmedPassageChangesTheReaderAndLiteralReadingContinues() async throws {
        let engine = DelayedMatcher()
        let s = reader(engine)
        defer { if s.settingsWritesAreIdleForTesting { try? FileManager.default.removeItem(at: directory) } }
        s.followVoice(true)
        s.chooseIntelligence(.apple)
        s.start()
        defer { s.end() }
        try await waitFor { s.hybrid.state == .ready }
        var votes = 0
        let apply = s.hybrid.onChoice
        s.hybrid.onChoice = { answer, request in
            apply?(answer, request)
            votes += 1
        }
        s.play()
        s.speech.onTranscript?(.init(first))
        try await waitFor { engine.reply != nil }
        engine.answer(2)
        try await waitFor { votes == 1 }
        #expect(s.frame?.index == 0)
        s.speech.onTranscript?(.init(next, isFinal: true))
        try await waitFor { engine.reply != nil }
        engine.answer(2)
        try await waitFor { s.frame?.index == 2 }
        s.speech.onTranscript?(.init("Bring the key light"))
        #expect(s.frame?.index == 5 && s.frame?.guideIndex == 6)
        #expect(engine.requests.count == 2)
        await s.waitForSettingsWrites()
    }

    @Test func regularReadingDoesNotWaitForInferenceAndLateRepliesCannotMoveIt() async throws {
        let engine = DelayedMatcher()
        let s = reader(engine)
        defer { if s.settingsWritesAreIdleForTesting { try? FileManager.default.removeItem(at: directory) } }
        s.chooseIntelligence(.e2b)
        s.followVoice(true)
        s.start()
        defer { s.end() }
        try await waitFor { s.hybrid.state == .ready }
        s.play()
        s.speech.onTranscript?(.init(first))
        try await waitFor { engine.reply != nil }
        s.speech.onTranscript?(.init(next))
        s.speech.onTranscript?(.init(next + " over here"))
        #expect(engine.requests.count == 1)
        engine.answer(2)
        try await waitFor { engine.reply != nil }
        #expect(engine.requests.count == 2 && engine.requests.last?.transcript.hasSuffix("over here") == true)
        s.speech.onTranscript?(.init("Opening remarks"))
        #expect(s.frame?.index == 1)
        s.pause()
        s.step(1)
        engine.answer(3)
        try await Task.sleep(for: .milliseconds(25))
        #expect(s.frame?.index == 2 && s.frame?.paused == true)
        await s.waitForSettingsWrites()
    }

    @Test func modelFailureKeepsMicrophoneAndReaderRunning() async throws {
        let engine = DelayedMatcher()
        let s = reader(engine)
        defer { if s.settingsWritesAreIdleForTesting { try? FileManager.default.removeItem(at: directory) } }
        s.chooseIntelligence(.e4b)
        s.followVoice(true)
        s.start()
        defer { s.end() }
        try await waitFor { s.hybrid.state == .ready }
        s.play()
        s.speech.onTranscript?(.init(first))
        try await waitFor { engine.reply != nil }
        engine.reply?.resume(throwing: PrompterMatcherError.unavailable)
        engine.reply = nil
        try await waitFor { s.hybrid.state != .ready }
        guard case .fallback = s.hybrid.state else { Issue.record("Missing fallback"); return }
        s.speech.onTranscript?(.init("Opening remarks"))
        #expect(s.followsVoice && s.speech.active && s.frame?.paused == false)
        #expect(s.frame?.index == 1 && s.intelligence == .e4b)
        await s.waitForSettingsWrites()
    }

    @Test func failedStartupDoesNotLosePreferenceAndDemoKeepsModelsOff() async throws {
        let engine = DelayedMatcher()
        engine.failStart = true
        let s = reader(engine)
        defer { if s.settingsWritesAreIdleForTesting { try? FileManager.default.removeItem(at: directory) } }
        s.chooseIntelligence(.apple)
        s.followVoice(true)
        s.start()
        defer { s.end() }
        try await waitFor { s.hybrid.state != .preparing }
        guard case .fallback = s.hybrid.state else { Issue.record("Missing startup fallback"); return }
        #expect(s.followsVoice && s.intelligence == .apple && engine.stopped == 1)
        s.setDemo(true)
        s.chooseIntelligence(.e4b)
        s.followVoice(true)
        s.start()
        #expect(!s.followsVoice && s.hybrid.state == .idle && engine.prepared == 1)
        s.setDemo(false)
        #expect(s.intelligence == .apple && s.followsVoice && !s.speech.active)
        await s.waitForSettingsWrites()
    }

    @Test func rejectsInvalidChoicesAndClipsSpeech() {
        let prompt = PrompterMatchPrompt(.init(transcript: "I have a different idea.", candidates: ["A", "B"]))
        #expect(prompt.choice(" 2\n") == 2)
        for invalid in ["", "3", "12", "-1", "1.", "Answer 2"] { #expect(prompt.choice(invalid) == 0) }
        let long = PrompterTranscript((1...80).map(String.init).joined(separator: " "), isFinal: true)
        #expect(long.isFinal && long.text.hasPrefix("17 ") && long.text.hasSuffix(" 80"))
    }

    @Test func appleVerifiesOnlyThePreviouslySuggestedLine() throws {
        var playback = try PrompterPlayback(text: "First thought. Second thought. Last thought.")
        playback.play()
        let initial = playback.hearHybrid(first, isFinal: false)
        let firstRequest = try #require(initial)
        #expect(firstRequest.confirmation == nil)
        playback.applyHybrid(2, for: firstRequest)
        let updated = playback.hearHybrid(next, isFinal: false)
        let secondRequest = try #require(updated)
        #expect(secondRequest.confirmation == 2)
        let check = PrompterMatchPrompt(secondRequest, verifyChoice: true)
        #expect(check.user.contains("Second thought."))
        #expect(!check.user.contains("First thought.") && !check.system.contains("Last thought."))
        #expect(check.choice("1") == 2 && check.choice("2") == 0 && check.choice("0") == 0)
        #expect(PrompterMatchPrompt(secondRequest).choice("1") == 1)
    }
}
