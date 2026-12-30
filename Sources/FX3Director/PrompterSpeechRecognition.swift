import AVFoundation
import Speech

/// The selected input converts audio to the recognizer's PCM format before delivery.
/// Both paths require on-device recognition. Neither writes audio to disk.
struct PrompterRecognition {
    typealias Attach = ((@Sendable (CMSampleBuffer) -> Void)?) -> Void
    typealias Report = @MainActor (String) -> Void
    let format: AVAudioFormat
    let listen: @MainActor (@escaping Attach, @escaping Report) async throws -> Void

    static func english(in locales: [Locale], preferred: [String] = Locale.preferredLanguages) -> Locale? {
        let english = locales.filter { $0.language.languageCode?.identifier == "en" }
        for choice in preferred + ["en-US", "en-GB"] {
            if let match = english.first(where: { $0.language == Locale(identifier: choice).language }) {
                return match
            }
        }
        return english.first
    }

    @MainActor static func prepare(status: @escaping Report) async throws -> PrompterRecognition {
        status("Preparing English voice tracking…")
        #if compiler(>=6.2)
        if #available(macOS 26, *), SpeechTranscriber.isAvailable {
            let installed = english(in: await SpeechTranscriber.installedLocales)
            let supported = await SpeechTranscriber.supportedLocales
            if let locale = installed ?? english(in: supported) {
                try Task.checkCancellation()
                let model = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
                if let request = try await AssetInventory.assetInstallationRequest(supporting: [model]) {
                    try Task.checkCancellation()
                    status("Downloading the English speech model…")
                    do {
                        try await request.downloadAndInstall()
                    } catch {
                        throw PrompterSpeechError("Can’t download the English speech model. Check your connection and try again.")
                    }
                }
                try Task.checkCancellation()
                guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [model]) else {
                    throw PrompterSpeechError("English voice tracking is unavailable on this Mac.")
                }
                return PrompterRecognition(format: format) { attach, send in
                    try await analyze(locale: locale, format: format, attach: attach, send: send)
                }
            }
        }
        #endif
        try Task.checkCancellation()
        let allowed = await withCheckedContinuation { reply in
            // Speech may deliver authorization on a background queue.
            SFSpeechRecognizer.requestAuthorization { @Sendable result in
                reply.resume(returning: result == .authorized)
            }
        }
        guard allowed else {
            throw PrompterSpeechError("Allow Speech Recognition in System Settings → Privacy & Security.")
        }
        try Task.checkCancellation()
        let options = ["en-US", "en-GB"].compactMap { SFSpeechRecognizer(locale: Locale(identifier: $0)) }
        guard let local = options.first(where: { $0.supportsOnDeviceRecognition && $0.isAvailable }),
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true) else {
            throw PrompterSpeechError("Local English speech is unavailable. Check Dictation in System Settings → Keyboard.")
        }
        return PrompterRecognition(format: format) { attach, send in
            try await dictate(local, attach: attach, send: send)
        }
    }

    #if compiler(>=6.2)
    @available(macOS 26, *)
    @MainActor private static func analyze(locale: Locale, format: AVAudioFormat, attach: Attach, send: Report) async throws {
        let model = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        let analyzer = SpeechAnalyzer(modules: [model])
        let (audio, writer) = AsyncThrowingStream<AnalyzerInput, Error>.makeStream(bufferingPolicy: .bufferingNewest(64))
        attach { sample in
            // Copy out of AVFoundation's sample pool before yielding to the async analyzer.
            guard let pcm = Self.copyAudio(sample, format: format) else {
                writer.finish(throwing: PrompterSpeechError("The microphone audio format changed. Restart voice tracking."))
                return
            }
            writer.yield(AnalyzerInput(buffer: pcm))
        }
        defer { writer.finish() }
        try await withTaskCancellationHandler {
            try await analyzer.prepareToAnalyze(in: format)
            try Task.checkCancellation()
            try await analyzer.start(inputSequence: audio)
            for try await result in model.results {
                try Task.checkCancellation()
                let words = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                if !words.isEmpty { send(words) }
                if result.isFinal { send("") }
            }
        } onCancel: {
            writer.finish()
            Task { await analyzer.cancelAndFinishNow() }
        }
    }
    #endif

    static func copyAudio(_ sample: CMSampleBuffer, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let count = CMSampleBufferGetNumSamples(sample)
        guard count > 0, count <= Int(Int32.max),
              let description = CMSampleBufferGetFormatDescription(sample),
              let actual = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              actual.mSampleRate == format.sampleRate, actual.mChannelsPerFrame == format.channelCount,
              actual.mBitsPerChannel == format.streamDescription.pointee.mBitsPerChannel,
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { return nil }
        pcm.frameLength = AVAudioFrameCount(count)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(count),
                                                          into: pcm.mutableAudioBufferList) == noErr else { return nil }
        return pcm
    }

    /// Older macOS versions can end a recognition task after a pause or a long utterance.
    /// Continue with a new local request, but stop if the service repeatedly fails on startup.
    @MainActor private static func dictate(_ local: SFSpeechRecognizer, attach: Attach, send: Report) async throws {
        var failures = 0
        while !Task.isCancelled {
            guard local.supportsOnDeviceRecognition, local.isAvailable else {
                throw PrompterSpeechError("Local English recognition is no longer available.")
            }
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.requiresOnDeviceRecognition = true
            request.shouldReportPartialResults = true
            request.taskHint = .dictation
            let (results, writer) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(8))
            let started = ContinuousClock.now
            let task = local.recognitionTask(with: request) { @Sendable result, error in
                if let words = result?.bestTranscription.formattedString, !words.isEmpty { writer.yield(words) }
                if result?.isFinal == true || error != nil { writer.finish() }
            }
            // The capture lock serializes append with detach, before endAudio below.
            nonisolated(unsafe) let audio = request
            attach { audio.appendAudioSampleBuffer($0) }
            var heard = false
            for await words in results {
                guard !Task.isCancelled else { break }
                heard = true
                send(words)
            }
            attach(nil)
            request.endAudio()
            task.cancel()
            try Task.checkCancellation()
            if heard { send("") }
            failures = heard || started.duration(to: .now) >= .seconds(2) ? 0 : failures + 1
            if failures >= 3 { throw PrompterSpeechError("Local dictation stopped. Check your microphone and Dictation settings.") }
            if failures > 0 { try await Task.sleep(for: .milliseconds(300)) }
        }
    }
}
