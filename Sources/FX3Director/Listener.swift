import AVFoundation
import Speech

/// Hears the person through the microphone and turns speech into text on this Mac. Sound never leaves it.
@MainActor final class Listener: ObservableObject {
    /// What they are saying right now.
    @Published private(set) var hearing = ""
    @Published private(set) var isOpen = false
    @Published private(set) var microphone = ""
    /// A finished sentence.
    var onHeard: (String) -> Void = { _ in }
    /// Called while they are still talking.
    var onPartial: (String) -> Void = { _ in }
    var onProblem: (String) -> Void = { _ in }
    /// True while the director's own voice is in the room, or a take is running.
    var deaf: () -> Bool = { false }

    /// They are on a call in another app.
    @Published private(set) var inCall = false
    private var checked = Date.distantPast
    private let feed = Feed()
    private var session: AVCaptureSession?
    private var task: SFSpeechRecognitionTask?
    private var watch: Task<Void, Never>?
    private var changed = Date.distantPast, turn = 0, wasDeaf = false, opening = false, failures = 0
    private let recognizer: SFSpeechRecognizer? = ["en-US", "en-GB"].lazy.compactMap { SFSpeechRecognizer(locale: Locale(identifier: $0)) }.first { $0.supportsOnDeviceRecognition }
    /// Names the recogniser would otherwise mishear.
    static let words = ["Director", "Amaran", "softbox", "FX3", "OBS", "curtain", "lamp", "tripod"] + (Recipe.day + Recipe.night).map(\.name)

    static func pick() -> AVCaptureDevice? { Rig.mine.audioInput }

    /// Checks only: hears a sound file at normal speed instead of the microphone.
    func open(file: URL) async throws {
        guard await Self.askSpeech() else { throw CameraError("speech recognition not allowed") }
        let f = try AVAudioFile(forReading: file), n = AVAudioFrameCount(f.processingFormat.sampleRate / 10)
        isOpen = true; listen()
        watch = Task { [weak self] in while !Task.isCancelled { self?.tick(); try? await Task.sleep(for: .milliseconds(100)) } }
        Task { [weak self] in
            while let self, isOpen, let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: n) {
                if f.framePosition < f.length { try? f.read(into: b, frameCount: n) }
                if b.frameLength == 0 { b.frameLength = n; for c in 0..<Int(b.format.channelCount) { b.floatChannelData?[c].update(repeating: 0, count: Int(n)) } }
                feed.request?.append(b)
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private var generation = 0
    func open() async {
        guard !isOpen, !opening else { return }
        let start = generation
        opening = true; defer { opening = false }
        let speech = await Self.askSpeech(), mic = await AVCaptureDevice.requestAccess(for: .audio)
        guard start == generation, !Task.isCancelled else { return }
        guard speech, mic else { onProblem("I'm not allowed to hear you yet. Open System Settings, Privacy & Security, and switch FX3 Director on under both Microphone and Speech Recognition."); return }
        guard recognizer != nil else { onProblem("This Mac can't turn speech into text by itself yet. Switch on Dictation in System Settings, Keyboard."); return }
        guard let d = Self.pick(), let input = try? AVCaptureDeviceInput(device: d) else { onProblem("Check the microphone selection in rig.json. The input is missing or ambiguous."); return }
        let s = AVCaptureSession(), out = AVCaptureAudioDataOutput()
        out.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
        guard s.canAddInput(input), s.canAddOutput(out) else { onProblem("I couldn't use \(d.localizedName)."); return }
        s.addInput(input); s.addOutput(out); out.setSampleBufferDelegate(feed, queue: feed.queue)
        session = s; microphone = d.localizedName; isOpen = true; wasDeaf = false; failures = 0
        nonisolated(unsafe) let run = s
        await Task.detached { run.startRunning() }.value
        guard isOpen, session === s else { s.stopRunning(); return }
        listen()
        watch = Task { [weak self] in while !Task.isCancelled { self?.tick(); try? await Task.sleep(for: .milliseconds(100)) } }
    }

    func close() {
        generation += 1
        guard isOpen else { return }
        isOpen = false; watch?.cancel(); watch = nil; drop()
        if let s = session { nonisolated(unsafe) let run = s; Task.detached { run.stopRunning() } }
        session = nil
    }

    private nonisolated static func askSpeech() async -> Bool { await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) } } }

    /// Forgets the sentence in progress.
    private func drop() { turn += 1; feed.request = nil; task?.cancel(); task = nil; hearing = "" }

    /// One recognition per sentence, so each starts clean.
    private func listen() {
        guard isOpen, let r = recognizer else { return }
        drop(); let mine = turn
        let q = SFSpeechAudioBufferRecognitionRequest()
        q.requiresOnDeviceRecognition = true; q.shouldReportPartialResults = true; q.contextualStrings = Self.words; q.taskHint = .dictation
        task = r.recognitionTask(with: q) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString, failed = error != nil, off = (error as NSError?).map { $0.domain == "kLSRErrorDomain" && $0.code == 201 } ?? false
            Task { @MainActor in self?.got(text, failed: failed, off: off, turn: mine) }
        }
        feed.request = q
    }

    private func got(_ text: String?, failed: Bool, off: Bool, turn t: Int) {
        guard t == turn, isOpen else { return }
        if off { close(); onProblem("Dictation is switched off on this Mac, so I can't hear you. Switch it on in System Settings, Keyboard, then click the microphone button."); return }
        if let text, !text.isEmpty, text != hearing { hearing = text; changed = Date(); failures = 0; onPartial(text) }
        guard failed else { return }
        // Silence ends a recognition with an error too, so only a long run of them is a real fault.
        if !hearing.isEmpty { finish(); return }
        failures += 1
        Task { try? await Task.sleep(for: .milliseconds(min(2000, 200 * failures))); if t == turn { listen() } }
    }

    private func tick() {
        if session != nil, Date().timeIntervalSince(checked) > 1 { checked = Date(); let c = Voice.inCall; if c != inCall { inCall = c } }
        let d = deaf() || inCall
        if d { if !wasDeaf { drop() }; wasDeaf = true; return }
        // A short pause first, so the end of the director's own sentence isn't taken for theirs.
        if wasDeaf { wasDeaf = false; let t = turn; Task { try? await Task.sleep(for: .milliseconds(350)); if t == turn, !deaf() { listen() } }; return }
        // People pause while thinking, so wait a moment longer after only a few words.
        let words = hearing.split(separator: " ").count
        if words > 0, Date().timeIntervalSince(changed) > (words < 3 ? 1.6 : 1.3) { finish() }
    }
    private func finish() { let t = hearing; listen(); onHeard(t) }

    /// Hands sound to the recogniser from the capture queue.
    private final class Feed: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
        let queue = DispatchQueue(label: "listener")
        private let lock = NSLock(); private var current: SFSpeechAudioBufferRecognitionRequest?
        var request: SFSpeechAudioBufferRecognitionRequest? {
            get { lock.withLock { current } }
            set { let old = lock.withLock { let o = current; current = newValue; return o }; if old !== newValue { old?.endAudio() } }
        }
        func captureOutput(_ o: AVCaptureOutput, didOutput b: CMSampleBuffer, from c: AVCaptureConnection) { request?.appendAudioSampleBuffer(b) }
    }
}

/// What a spoken sentence means, when it is simple enough not to need thinking about.
enum Spoken: Equatable {
    private static let number = ["1": "one", "2": "two", "3": "three", "4": "four"]
    case done, skip, stop, ack, direct, set(Slot), talk(String)
    init(_ raw: String, directing: Bool, day: Bool = true, name: (Slot) -> String) {
        let t = raw.lowercased().filter { $0.isLetter || $0.isNumber || $0 == " " }.trimmingCharacters(in: .whitespaces)
        let plain = t.replacingOccurrences(of: "^(okay|ok|yeah|yes|alright|right|hey|director) ", with: "", options: .regularExpression)
        if ["okay", "ok", "yes", "yeah", "yep", "sure", "alright", "right", "one second", "hold on", "wait", "give me a second", "hang on"].contains(t) { self = .ack; return }
        if ["stop", "stop it", "stop directing", "stop talking", "cancel", "be quiet", "thats enough"].contains(plain) { self = .stop; return }
        if directing {
            if ["done", "its done", "im done", "all done", "did it", "i did it", "ive done it", "thats done", "finished"].contains(plain) { self = .done; return }
            if ["skip", "skip it", "skip this", "skip that", "skip this one", "next"].contains(plain) { self = .skip; return }
        } else {
            if ["direct me", "start directing", "direct me please", "can you direct me"].contains(plain) { self = .direct; return }
        }
        do {
            // "Switch to dark study", but not "what is dark study for".
            if plain.range(of: "^(please |can you |could you |lets |let us |i want to )*(use|try|switch to|go to|change to|put on|open|do) ", options: .regularExpression) != nil,
               let s = Slot.allCases.first(where: { $0.isDay == day && plain.hasSuffix("set \($0.rawValue.suffix(1))") || plain.hasSuffix("set " + Self.number[$0.rawValue.suffix(1).description]!) && $0.isDay == day }) ?? Slot.allCases.first(where: { plain.contains(name($0).lowercased().filter { $0.isLetter || $0.isNumber || $0 == " " }) }) { self = .set(s); return }
        }
        self = .talk(raw)
    }
}
