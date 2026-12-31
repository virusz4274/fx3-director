import AVFoundation
import Testing
@testable import FX3Director

/// A simulated microphone. It can deliver a result or a late callback after cancellation.
private final class TestPrompterInput: PrompterSpeechSession, @unchecked Sendable {
    let name = "Simulated input"
    @MainActor var reports: [PrompterRecognition.Transcript] = []
    @MainActor var vocabulary: [[String]] = []
    private let lock = NSLock()
    private var stopped = false
    private var missing = false
    var level: Double? { lock.withLock { missing ? nil : 0.6 } }
    var closed: Bool { lock.withLock { stopped } }
    func disconnect() { lock.withLock { missing = true } }
    func close() { lock.withLock { stopped = true } }
    @MainActor func recognize(hints: [String], _ send: @escaping PrompterRecognition.Transcript) async throws {
        vocabulary.append(hints)
        reports.append(send)
        try await Task.sleep(for: .seconds(10))
    }
}

@MainActor struct PrompterSpeechTests {
    private func waitFor(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !ready() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(ready())
    }

    @Test func meterOnlyAndDisconnect() async throws {
        let input = TestPrompterInput()
        let speech = PrompterSpeech { device, testing, _ in
            #expect(device == "pinned")
            #expect(testing)
            return input
        }
        var failures: [String] = []
        speech.onFailure = { failures.append($0) }
        #expect(!speech.active)
        speech.start(deviceID: "pinned", testing: true)
        try await waitFor { speech.level > 0 }
        speech.resetTranscript()
        #expect(speech.level == 0.6)
        #expect(speech.status.contains(input.name))
        #expect(input.reports.isEmpty)
        input.disconnect()
        try await waitFor { !speech.active }
        #expect(input.closed)
        #expect(speech.level == 0)
        #expect(failures.count == 1)
        #expect(failures.first?.contains(input.name) == true)
    }

    @Test func manualMoveAndStopDiscardEarlierSpeech() async throws {
        let input = TestPrompterInput()
        let speech = PrompterSpeech { _, _, _ in input }
        var text: [PrompterTranscript] = []
        speech.onTranscript = { text.append($0) }
        speech.start(deviceID: "", testing: false, hints: ["Fujifilm"])
        try await waitFor { input.reports.count == 1 }
        input.reports[0](.init("First"))
        input.reports[0](.init("First  line", isFinal: true))
        input.reports[0](.interrupted)
        speech.resetTranscript()
        input.reports[0](.init("stale"))
        try await waitFor { input.reports.count == 2 }
        #expect(input.vocabulary == [["Fujifilm"], ["Fujifilm"]])
        #expect(!input.closed)
        input.reports[1](.init("Next"))
        speech.stop()
        input.reports[1](.init("late"))
        #expect(text == [.init("First"), .init("First line", isFinal: true), .interrupted, .init("Next")])
        #expect(input.closed)
        #expect(!speech.active)
    }

    @Test func fallbackOnlyBeforeFirstResultWithCompatibleInput() async throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let other = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        enum Failure: Error { case unavailable }
        var attempts = 0
        var delivered: [String] = []
        let backup = PrompterRecognition(engine: .transcription, format: format) { _, _, send in
            attempts += 1
            send(.init("Fallback"))
        }
        let unavailable = PrompterRecognition(engine: .dictation, format: format) { _, _, _ in throw Failure.unavailable }
        try await unavailable.fallingBack(to: backup).listen({ _ in }, []) { delivered.append($0.text) }
        let empty = PrompterRecognition(engine: .dictation, format: format) { _, _, _ in }
        try await empty.fallingBack(to: backup).listen({ _ in }, []) { delivered.append($0.text) }
        #expect(attempts == 2 && delivered == ["Fallback", "Fallback"])

        let running = PrompterRecognition(engine: .dictation, format: format) { _, hints, send in
            send(.init(hints[0]))
            throw Failure.unavailable
        }
        let cancelled = PrompterRecognition(engine: .dictation, format: format) { _, _, _ in throw CancellationError() }
        let micError = PrompterRecognition(engine: .dictation, format: format) { _, _, _ in
            throw PrompterSpeechError("Input format changed")
        }
        let incompatible = PrompterRecognition(engine: .dictation, format: other, listen: unavailable.listen)
        for primary in [running, cancelled, micError, incompatible] {
            do {
                try await primary.fallingBack(to: backup).listen({ _ in }, ["Fujifilm"]) { delivered.append($0.text) }
                Issue.record("Unexpected restart")
            } catch { /* Pass the failure to the session. */ }
        }
        #expect(attempts == 2 && delivered == ["Fallback", "Fallback", "Fujifilm"])
    }

    @Test func latePermissionCannotStartOrChangeANewSession() async throws {
        let first = TestPrompterInput()
        let second = TestPrompterInput()
        var waiting: CheckedContinuation<Void, Never>?
        let speech = PrompterSpeech { device, _, progress in
            if device == "second" { return second }
            await withCheckedContinuation { waiting = $0 }
            progress("Stale")
            return first
        }
        speech.start(deviceID: "first", testing: false)
        try await waitFor { waiting != nil }
        speech.start(deviceID: "second", testing: false)
        try await waitFor { second.reports.count == 1 }
        waiting?.resume()
        try await waitFor { first.closed }
        #expect(speech.status != "Stale")
        #expect(first.reports.isEmpty)
        #expect(!second.closed)
        speech.stop()
    }

    @Test func missingPinnedInputFailsWithoutRetryingDefault() async throws {
        var attempted: [String] = []
        let speech = PrompterSpeech { id, _, _ in
            attempted.append(id)
            throw PrompterSpeechError("Missing microphone")
        }
        speech.start(deviceID: "gone", testing: false)
        try await waitFor { !speech.active }
        #expect(speech.status == "Missing microphone")
        #expect(attempted == ["gone"])
    }

    @Test func selectsAnEnglishLocale() {
        let locales = ["fr_FR", "en_US", "en_GB"].map(Locale.init(identifier:))
        #expect(PrompterRecognition.english(in: locales, preferred: ["fr-FR", "en-GB"]) == locales[2])
        #expect(PrompterRecognition.english(in: [locales[0]], preferred: []) == nil)
        #expect(PrompterRecognition.english(in: locales, preferred: []) == locales[1])
    }

    @Test func copiesPCMBeforeCaptureReusesBuffer() throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true))
        let original = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32))
        original.frameLength = 32
        original.int16ChannelData?[0].update(repeating: 1234, count: 32)
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 16_000),
                                       presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var size = MemoryLayout<Int16>.size
        let code = CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
                                        makeDataReadyCallback: nil, refcon: nil, formatDescription: format.formatDescription,
                                        sampleCount: 32, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        try #require(code == noErr)
        let buffer = try #require(sample)
        let filled = CMSampleBufferSetDataBufferFromAudioBufferList(buffer, blockBufferAllocator: nil,
                                                                   blockBufferMemoryAllocator: nil, flags: 0,
                                                                   bufferList: original.audioBufferList)
        try #require(filled == noErr)
        try #require(CMSampleBufferSetDataReady(buffer) == noErr)
        let copy = try #require(PrompterRecognition.copyAudio(buffer, format: format))
        #expect(copy.frameLength == 32)
        #expect(copy.int16ChannelData?[0][31] == 1234)
        let wrong = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: true))
        #expect(PrompterRecognition.copyAudio(buffer, format: wrong) == nil)
    }
}
