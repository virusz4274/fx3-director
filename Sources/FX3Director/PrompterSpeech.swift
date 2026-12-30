import AVFoundation
import Combine
import Foundation

/// The prompter owns an independent microphone session. Opening the picker never starts it.
@MainActor final class PrompterSpeech: ObservableObject {
    @Published private(set) var level = 0.0
    @Published private(set) var status = "Microphone off"
    @Published private(set) var active = false

    /// A revised snapshot of this utterance. An empty string commits it before the next one.
    var onTranscript: ((String) -> Void)?
    var onFailure: ((String) -> Void)?

    typealias Open = @MainActor (String, Bool, @escaping @MainActor (String) -> Void) async throws -> any PrompterSpeechSession
    private let open: Open
    private var input: (any PrompterSpeechSession)?
    private var monitor: Task<Void, Never>?
    private var listener: Task<Void, Never>?
    private var generation = 0
    private var turn = 0
    private var testing = false
    private var hints: [String] = []

    init(open: @escaping Open = PrompterSpeechInput.open) { self.open = open }

    static func microphones() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio,
                                         position: .unspecified).devices.filter(\.isConnected)
    }

    func start(deviceID: String, testing: Bool, hints: [String] = []) {
        stop()
        self.testing = testing
        self.hints = testing ? [] : hints
        active = true
        status = "Checking microphone…"
        let run = generation
        monitor = Task { [weak self, open] in
            do {
                try Task.checkCancellation()
                let input = try await open(deviceID, testing) { [weak self] message in
                    guard self?.generation == run else { return }
                    self?.status = message
                }
                guard self?.generation == run else { input.close(); return }
                self?.input = input
                self?.status = testing ? "Testing · \(input.name)" : "Listening · \(input.name)"
                if !testing { self?.resetTranscript() }
                while !Task.isCancelled {
                    guard let value = input.level else {
                        throw PrompterSpeechError("Lost \(input.name). Reconnect it or choose another microphone.")
                    }
                    self?.level = value
                    try await Task.sleep(for: .milliseconds(80))
                }
            } catch {
                guard self?.generation == run else { return }
                self?.fail(error)
            }
        }
    }

    /// Reject late replies, including those already enqueued when playback moved.
    func resetTranscript() {
        guard !testing, let input else { return }
        turn += 1
        let current = turn
        let previous = listener
        previous?.cancel()
        listener = Task { [weak self, hints] in
            // The previous consumer must release the audio feed before the new one attaches.
            await previous?.value
            guard !Task.isCancelled else { return }
            do {
                try await input.recognize(hints: hints) { [weak self] text in
                    guard self?.turn == current else { return }
                    let words = text.split(whereSeparator: \.isWhitespace)
                    self?.onTranscript?(words.suffix(64).joined(separator: " "))
                }
                throw PrompterSpeechError("Voice tracking ended. Use manual controls or try again.")
            } catch {
                guard self?.turn == current else { return }
                self?.fail(error)
            }
        }
    }

    func stop() {
        generation += 1
        turn += 1
        monitor?.cancel()
        monitor = nil
        listener?.cancel()
        listener = nil
        input?.close()
        input = nil
        hints = []
        level = 0
        active = false
        status = "Microphone off"
    }

    private func fail(_ error: Error) {
        stop()
        status = (error as? PrompterSpeechError)?.message ?? "Voice tracking unavailable. Use manual controls or try again."
        onFailure?(status)
    }

    deinit {
        monitor?.cancel()
        listener?.cancel()
        input?.close()
    }
}

struct PrompterSpeechError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

protocol PrompterSpeechSession: AnyObject, Sendable {
    var name: String { get }
    var level: Double? { get }
    @MainActor func recognize(hints: [String], _ send: @escaping @MainActor (String) -> Void) async throws
    func close()
}

/// AVFoundation delivers samples on its own queue. The lock protects the meter and
/// the consumer swap. Only the session queue starts and stops capture.
private final class PrompterSpeechInput: NSObject, PrompterSpeechSession, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private static let sessions = DispatchQueue(label: "prompter.microphone.sessions")
    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private let device: AVCaptureDevice
    private let recognizer: PrompterRecognition?
    private let lock = NSLock()
    private var receive: (@Sendable (CMSampleBuffer) -> Void)?
    private var lastBuffer = ContinuousClock.now
    private var meter = 0.0
    private var closed = false
    var name: String { device.localizedName }

    @MainActor static func open(deviceID: String, testing: Bool, status: @escaping @MainActor (String) -> Void) async throws -> any PrompterSpeechSession {
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw PrompterSpeechError("Allow microphone access in System Settings → Privacy & Security → Microphone.")
        }
        try Task.checkCancellation()
        let selected = deviceID.isEmpty ? AVCaptureDevice.default(for: .audio) : AVCaptureDevice(uniqueID: deviceID)
        guard let selected, selected.isConnected, selected.hasMediaType(.audio) else {
            throw PrompterSpeechError("The selected microphone is missing. Reconnect it or choose another.")
        }
        let recognition = testing ? nil : try await PrompterRecognition.prepare(status: status)
        try Task.checkCancellation()
        status("Opening \(selected.localizedName)…")
        let input = try PrompterSpeechInput(device: selected, recognizer: recognition)
        await withTaskCancellationHandler {
            await withCheckedContinuation { ready in
                sessions.async {
                    if !input.lock.withLock({ input.closed }) { input.session.startRunning() }
                    ready.resume()
                }
            }
        } onCancel: { input.close() }
        guard input.session.isRunning, selected.isConnected, !Task.isCancelled else {
            input.close()
            throw PrompterSpeechError("Couldn’t start \(selected.localizedName). Check the microphone and try again.")
        }
        input.lock.withLock { input.lastBuffer = .now }
        return input
    }

    private init(device: AVCaptureDevice, recognizer: PrompterRecognition?) throws {
        self.device = device
        self.recognizer = recognizer
        super.init()
        if let format = recognizer?.format { output.audioSettings = format.settings }
        guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
            throw PrompterSpeechError("Couldn’t open \(name). Check the microphone and try again.")
        }
        session.addInput(input)
        guard session.canAddOutput(output) else { throw PrompterSpeechError("Couldn’t read audio from \(name).") }
        session.addOutput(output)
        output.setSampleBufferDelegate(self, queue: DispatchQueue(label: "prompter.microphone.samples"))
    }

    var level: Double? {
        guard device.isConnected, session.isRunning else { return nil }
        return lock.withLock { lastBuffer.duration(to: .now) < .seconds(3) ? meter : nil }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        let power = connection.audioChannels.map(\.averagePowerLevel).max() ?? -160
        lock.withLock {
            lastBuffer = .now
            meter = min(1, max(0, (Double(power) + 60) / 60))
            receive?(sample)
        }
    }

    @MainActor func recognize(hints: [String], _ send: @escaping @MainActor (String) -> Void) async throws {
        guard let recognizer else { return }
        defer { lock.withLock { receive = nil } }
        try await recognizer.listen({ [weak self] consumer in
            guard let self else { return }
            self.lock.withLock { if !self.closed { self.receive = consumer } }
        }, hints, send)
    }

    func close() {
        let wasOpen = lock.withLock {
            guard !closed else { return false }
            closed = true
            receive = nil
            return true
        }
        guard wasOpen else { return }
        Self.sessions.async { [self] in
            output.setSampleBufferDelegate(nil, queue: nil)
            session.stopRunning()
        }
    }
}
