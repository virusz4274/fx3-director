import AVFoundation
import Speech

/// Each snapshot replaces the last hypothesis. A recognizer restart discards
/// the unfinished utterance and must never turn it into a confirmed match.
struct PrompterTranscript: Equatable, Sendable {
    let text: String
    let isFinal: Bool

    init(_ text: String, isFinal: Bool = false) {
        self.text = text.split(whereSeparator: \.isWhitespace).suffix(64).joined(separator: " ")
        self.isFinal = isFinal
    }

    static let interrupted = Self("")
}

/// The selected input converts audio to the recognizer's PCM format before delivery.
/// All paths require on-device recognition. None writes audio to disk.
struct PrompterRecognition {
    typealias Attach = ((@Sendable (CMSampleBuffer) -> Void)?) -> Void
    typealias Report = @MainActor (String) -> Void
    typealias Transcript = @MainActor (PrompterTranscript) -> Void
    enum Engine { case dictation, transcription, legacy }
    let engine: Engine   // First choice. A compatible backup can take over during startup.
    let format: AVAudioFormat
    let listen: @MainActor (@escaping Attach, [String], @escaping Transcript) async throws -> Void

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
        if #available(macOS 26, *) {
            var dictation = english(in: await DictationTranscriber.installedLocales)
            var speech = SpeechTranscriber.isAvailable ? english(in: await SpeechTranscriber.installedLocales) : nil
            // Use installed assets offline. Only request a download if neither model is ready.
            if dictation == nil && speech == nil {
                dictation = english(in: await DictationTranscriber.supportedLocales)
            }
            var primary: PrompterRecognition?
            var setupFailed = false
            if let dictation {
                do {
                    primary = try await prepareModel(.dictation, status: status, make: {
                        DictationTranscriber(locale: dictation, preset: .progressiveLongDictation)
                    }, text: { $0.text })
                } catch { setupFailed = true }
            }
            try Task.checkCancellation()
            if primary == nil, speech == nil, SpeechTranscriber.isAvailable {
                speech = english(in: await SpeechTranscriber.supportedLocales)
            }
            if let speech {
                do {
                    let backup = try await prepareModel(.transcription, status: status, allowDownload: primary == nil, make: {
                        SpeechTranscriber(locale: speech, preset: .progressiveTranscription)
                    }, text: { $0.text })
                    try Task.checkCancellation()
                    if let backup { return primary?.fallingBack(to: backup) ?? backup }
                } catch { setupFailed = true }
            }
            try Task.checkCancellation()
            if let primary { return primary }
            if setupFailed {
                throw PrompterSpeechError("Can’t prepare the English speech model. Check your connection and try again.")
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
        return PrompterRecognition(engine: .legacy, format: format) { attach, hints, send in
            try await dictate(local, attach: attach, hints: hints, send: send)
        }
    }

    /// An installed dictation model can still fail to start. Reuse the input
    /// only for a compatible format and never switch under a running transcript.
    func fallingBack(to backup: Self) -> Self {
        guard format == backup.format else { return self }
        return Self(engine: engine, format: format) { attach, hints, send in
            var started = false
            do {
                try await listen(attach, hints) { words in
                    if !words.text.isEmpty { started = true }
                    send(words)
                }
            } catch {
                guard !started, !(error is CancellationError), !(error is PrompterSpeechError) else { throw error }
            }
            try Task.checkCancellation()
            guard !started else { return }
            attach(nil)
            try await backup.listen(attach, hints, send)
        }
    }

    #if compiler(>=6.2)
    @available(macOS 26, *)
    @MainActor private static func prepareModel<M: SpeechModule>(
        _ engine: Engine, status: @escaping Report, allowDownload: Bool = true,
        make: @escaping () -> M, text: @escaping (M.Result) -> AttributedString
    ) async throws -> Self? {
        try Task.checkCancellation()
        let model = make()
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [model]) {
            guard allowDownload else { return nil }
            try Task.checkCancellation()
            status("Downloading the English speech model…")
            try await request.downloadAndInstall()
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [model]) else { return nil }
        return Self(engine: engine, format: format) { attach, hints, send in
            // Each manual seek starts a new analyzer with a fresh results stream.
            status(engine == .dictation ? "Listening with Dictation" : "Listening with Speech Transcriber")
            try await analyze(make(), text: text, format: format, attach: attach,
                              hints: engine == .dictation ? hints : [], send: send)
        }
    }

    @available(macOS 26, *)
    @MainActor private static func analyze<M: SpeechModule>(
        _ model: M, text: (M.Result) -> AttributedString, format: AVAudioFormat,
        attach: Attach, hints: [String], send: Transcript
    ) async throws {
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
        defer { writer.finish(); attach(nil) }
        try await withTaskCancellationHandler {
            if !hints.isEmpty {
                let context = AnalysisContext()
                context.contextualStrings[.general] = hints
                // A rejected hint should not disable voice tracking.
                try? await analyzer.setContext(context)
                try Task.checkCancellation()
            }
            try await analyzer.prepareToAnalyze(in: format)
            try Task.checkCancellation()
            try await analyzer.start(inputSequence: audio)
            for try await result in model.results {
                try Task.checkCancellation()
                let words = String(text(result).characters).trimmingCharacters(in: .whitespacesAndNewlines)
                if !words.isEmpty || result.isFinal { send(.init(words, isFinal: result.isFinal)) }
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
    @MainActor private static func dictate(_ local: SFSpeechRecognizer, attach: Attach, hints: [String], send: Transcript) async throws {
        var failures = 0
        while !Task.isCancelled {
            guard local.supportsOnDeviceRecognition, local.isAvailable else {
                throw PrompterSpeechError("Local English recognition is no longer available.")
            }
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.requiresOnDeviceRecognition = true
            request.shouldReportPartialResults = true
            request.taskHint = .dictation
            request.contextualStrings = hints
            let (results, writer) = AsyncStream<PrompterTranscript>.makeStream(bufferingPolicy: .bufferingNewest(8))
            let started = ContinuousClock.now
            let task = local.recognitionTask(with: request) { @Sendable result, error in
                if let result, error == nil {
                    writer.yield(.init(result.bestTranscription.formattedString, isFinal: result.isFinal))
                }
                if result?.isFinal == true || error != nil { writer.finish() }
            }
            // The capture lock serializes append with detach, before endAudio below.
            nonisolated(unsafe) let audio = request
            attach { audio.appendAudioSampleBuffer($0) }
            var heard = false, finalized = false
            for await words in results {
                guard !Task.isCancelled else { break }
                heard = heard || !words.text.isEmpty
                finalized = words.isFinal
                send(words)
            }
            attach(nil)
            request.endAudio()
            task.cancel()
            try Task.checkCancellation()
            if heard && !finalized { send(.interrupted) }
            failures = heard || started.duration(to: .now) >= .seconds(2) ? 0 : failures + 1
            if failures >= 3 { throw PrompterSpeechError("Local dictation stopped. Check your microphone and Dictation settings.") }
            if failures > 0 { try await Task.sleep(for: .milliseconds(300)) }
        }
    }
}
