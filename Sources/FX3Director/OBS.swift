import AVFoundation
import AppKit
import CryptoKit

/// What is being made. Each one has its own OBS scene and shape.
enum Format: String, CaseIterable, Identifiable {
    case rant = "Rant", vertical = "Vertical", call = "Sales call", live = "Live"
    var id: String { rawValue }
    var canvas: (w: Int, h: Int) { self == .vertical ? (1080, 1920) : (1920, 1080) }
    /// Other people are listening, so the director must stay silent and leave the picture alone.
    /// Subfolder that this kind of recording goes into.
    var folder: String {
        switch self { case .rant: return "Night Videos"; case .vertical: return "Reels"; case .call: return "Sales Calls"; case .live: return "Live Streams" }
    }
    var isPublic: Bool { self == .call || self == .live }
    var brief: String {
        switch self {
        case .rant: return "Format: one person talking straight to the lens, wide 16:9, for YouTube or cutting into clips."
        case .vertical: return "Format: vertical 9:16 reel. Only the middle third of this wide picture is kept, so the person must sit dead centre. Never ask them to rotate the camera; the app crops."
        case .call: return "Format: a recorded Google Meet sales call. Only this person is in the picture, wide 16:9, wearing headphones. They look at a screen near the camera, may talk for an hour, and must look trustworthy and natural, not moody. They can't get up during the call."
        case .live: return "Format: a live stream that may run for hours. Choose a look that survives movement and changing daylight."
        }
    }
}

@MainActor final class SoundLevels: ObservableObject {
    @Published var levels = (you: 0.0, them: 0.0)
    var at = Date.distantPast
}

/// Runs OBS through its built-in websocket. Uses its own scene collection and profile and never edits the user's others.
@MainActor final class OBS: ObservableObject {
    enum State: Equatable { case off, connecting, ready, problem(String) }
    static let name = "FX3 Director"
    // Keep the existing source name in saved scenes. OBS always uses the HDMI
    // capture card independently of the app's selected preview.
    static let camera = "FX3 HDMI", mic = "Microphone", callAudio = "Call audio"
    @Published var state: State = .off
    private(set) var sessionID = UUID()
    var recordingSince: Date?
    @Published var recordingUnknown = false {
        didSet { if recordingUnknown != oldValue { streamRevision &+= 1 } }
    }
    @Published var recording = false {
        didSet {
            if recording != oldValue {
                recordingSince = recording ? Date() : nil
                streamRevision &+= 1
            }
        }
    }
    @Published var streaming = false {
        didSet { if streaming != oldValue { streamRevision &+= 1 } }
    }
    // Unlike statusRevision, this survives ordinary polling. A stopped and
    // restarted stream must not inherit the previous stream's confirmation.
    var streamRevision: UInt64 = 0
    var streamMilliseconds: Int?
    @Published var seconds = 0
    @Published var format: Format = .rant {
        didSet { if format != oldValue { streamRevision &+= 1 } }
    }
    /// Set when the app didn't ask for a stop, e.g. OBS was closed mid-recording.
    var onLost: ((String) -> Void)?

    /// Kept apart so the meters don't redraw the whole window.
    let sound = SoundLevels()
    private var peaks = (you: 0.0, them: 0.0)
    var themLast = Date.distantPast, warned = false
    private var socket: URLSessionWebSocketTask?
    private var waiting: [String: CheckedContinuation<[String: Any], Error>] = [:]
    var poll: Task<Void, Never>?
    private var configFile: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/obs-studio/plugin_config/obs-websocket/config.json")
    }
    var folder: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/FX3 Director") }
    var active: Bool { recording || streaming }
    var isReady: Bool { state == .ready }
    static var running: NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier: "com.obsproject.obs-studio").first }

    var turn: [CameraColour: Bool] = [:]
    var applyingLook: Task<Void, Error>?
    var lookRevision = 0

    static let hd = "AVCaptureSessionPreset1920x1080"
    var boundInputs: (video: String, audio: String)?
    var inputValues: [String: (key: String, value: String)] = [:]
    var shapeChecked = Date.distantPast, shapeTold = false
    enum CommandKind { case recording, stream }
    /// Set alongside commandInFlight so another recorder never mistakes an
    /// unrelated or unknown OBS command for a stream-only confirmation.
    var commandKind: CommandKind?
    @Published var commandInFlight = false
    var statusRevision: UInt64 = 0
    typealias Request = @MainActor (String, [String: Any]) async throws -> [String: Any]
    private let transport: Request?

    init(transport: Request? = nil) { self.transport = transport }

    // MARK: Connect

    /// Opens OBS if needed, connects, and makes sure the scenes exist.
    func ensure() async throws {
        if state == .ready {
            guard !active, !recordingUnknown else { return }
            try await setUp()
            try await use(format)
            return
        }
        guard state != .connecting else { throw CameraError("OBS is still connecting.") }
        state = .connecting
        do {
            if Self.running == nil {
                try enableRemoteControl()
                guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.obsproject.obs-studio") else { throw CameraError("OBS isn't installed on this Mac.") }
                let c = NSWorkspace.OpenConfiguration(); c.activates = false
                _ = try await NSWorkspace.shared.openApplication(at: app, configuration: c)
            }
            // Already open with remote control off: OBS won't notice the file, so say so at once.
            else if !remoteControlOn { throw CameraError("OBS is open, but its remote control is off. Quit OBS, then choose Connect and set up OBS and I'll switch it on and reopen it.") }
            var last: Error = CameraError("OBS didn't answer.")
            var ok = false
            for _ in 0..<20 where !ok {
                do { try await handshake(); ok = true } catch { last = error; try await Task.sleep(for: .seconds(1)) }
            }
            guard ok else { throw CameraError("Couldn't reach OBS. Quit OBS and choose Connect and set up OBS, so remote control can be switched on. (\(last.localizedDescription))") }
            sessionID = UUID()
            try await setUp()
            state = .ready
            try await use(format)
            watch()
            guard !active else { return }
            // OBS forgets this each time it opens, and Google Meet shows nothing without it. A failure here mustn't stop recording from working.
            if (try? await call("GetVirtualCamStatus"))?["outputActive"] as? Bool == false { _ = try? await call("StartVirtualCam") }
        } catch {
            if let socket { socket.cancel(with: .goingAway, reason: nil); lost(socket) }
            state = .problem(error.localizedDescription)
            throw error
        }
    }

    private var remoteControlOn: Bool {
        ((try? JSONSerialization.jsonObject(with: Data(contentsOf: configFile))) as? [String: Any])?["server_enabled"] as? Bool == true
    }
    /// OBS only reads this file at launch. The password OBS generated stays in force.
    private func enableRemoteControl() throws {
        guard let d = try? Data(contentsOf: configFile), var j = try JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            throw CameraError("Open OBS once, then try again.")
        }
        if j["server_enabled"] as? Bool == true { return }
        j["server_enabled"] = true
        try JSONSerialization.data(withJSONObject: j, options: .prettyPrinted).write(to: configFile, options: .atomic)
    }

    private func handshake() async throws {
        let cfg = (try? JSONSerialization.jsonObject(with: Data(contentsOf: configFile))) as? [String: Any] ?? [:]
        let s = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:\(cfg["server_port"] as? Int ?? 4455)")!)
        s.maximumMessageSize = 32 << 20
        var accepted = false
        defer { if !accepted { s.cancel(with: .goingAway, reason: nil) } }
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            s.cancel(with: .goingAway, reason: nil)
        }
        defer { deadline.cancel() }
        s.resume()
        let hello = try await Self.read(s)
        var id: [String: Any] = ["rpcVersion": 1, "eventSubscriptions": 1 << 16] // sound levels only
        if let a = (hello["d"] as? [String: Any])?["authentication"] as? [String: Any], let salt = a["salt"] as? String, let ch = a["challenge"] as? String {
            func h(_ t: String) -> String { Data(SHA256.hash(data: Data(t.utf8))).base64EncodedString() }
            id["authentication"] = h(h((cfg["server_password"] as? String ?? "") + salt) + ch)
        }
        try await Self.write(s, ["op": 1, "d": id])
        guard try await Self.read(s)["op"] as? Int == 2 else { throw CameraError("OBS refused the connection.") }
        accepted = true
        socket = s
        Task { [weak self] in
            while let m = try? await Self.read(s), s === self?.socket {
                if m["op"] as? Int == 5 { self?.heard(m["d"] as? [String: Any] ?? [:]); continue }
                guard let d = m["d"] as? [String: Any], let id = d["requestId"] as? String, let c = self?.waiting.removeValue(forKey: id) else { continue }
                let st = d["requestStatus"] as? [String: Any]
                if st?["result"] as? Bool == true { c.resume(returning: d["responseData"] as? [String: Any] ?? [:]) }
                else { c.resume(throwing: Refused(code: st?["code"] as? Int ?? 0, text: "OBS: \(st?["comment"] as? String ?? "request failed (\(st?["code"] ?? 0))")")) }
            }
            self?.lost(s)
        }
    }
    /// OBS reports levels 20 times a second. Keep the loudest, and update the window five times a second.
    private func heard(_ d: [String: Any]) {
        guard d["eventType"] as? String == "InputVolumeMeters", let l = (d["eventData"] as? [String: Any])?["inputs"] as? [[String: Any]] else { return }
        for i in l {
            let p = (i["inputLevelsMul"] as? [[Double]] ?? []).compactMap { $0.count > 1 ? $0[1] : nil }.max() ?? 0
            if i["inputName"] as? String == Self.mic { peaks.you = max(peaks.you, p) }
            if i["inputName"] as? String == Self.callAudio { peaks.them = max(peaks.them, p) }
        }
        guard Date().timeIntervalSince(sound.at) > 0.2 else { return }
        if peaks.them > 0.003 { themLast = Date() }
        sound.levels = peaks; sound.at = Date(); peaks = (0, 0)
    }
    var disconnectWarning: String? {
        let activity: String
        switch (recording, streaming) {
        case (true, true): activity = "OBS last reported a recording and a live stream. Check both in OBS."
        case (true, false): activity = "OBS last reported a recording. Check the recording in OBS."
        case (false, true): activity = "OBS last reported a live stream. Check the stream in OBS."
        case (false, false):
            guard commandInFlight || recordingUnknown else { return nil }
            activity = "Check recording and streaming in OBS."
        }
        let reason = commandInFlight ? "OBS disconnected before confirming the command." : "OBS disconnected."
        return reason + " " + activity
    }

    private func lost(_ s: URLSessionWebSocketTask) {
        guard s === socket else { return }
        statusRevision &+= 1
        let warning = disconnectWarning
        if warning != nil { recordingUnknown = true }
        streamMilliseconds = nil
        socket = nil; poll?.cancel(); recording = false; streaming = false; state = .off
        waiting.values.forEach { $0.resume(throwing: CameraError("OBS disconnected.")) }; waiting = [:]
        if let warning { onLost?(warning) }
    }
    struct Refused: LocalizedError { let code: Int, text: String; var errorDescription: String? { text } }
    nonisolated private static func read(_ s: URLSessionWebSocketTask) async throws -> [String: Any] {
        let raw: Data
        switch try await s.receive() { case .string(let t): raw = Data(t.utf8); case .data(let d): raw = d; @unknown default: raw = Data() }
        return try JSONSerialization.jsonObject(with: raw) as? [String: Any] ?? [:]
    }
    nonisolated private static func write(_ s: URLSessionWebSocketTask, _ m: [String: Any]) async throws {
        try await s.send(.string(String(decoding: try JSONSerialization.data(withJSONObject: m), as: UTF8.self)))
    }

    @discardableResult func call(_ type: String, _ data: [String: Any] = [:]) async throws -> [String: Any] {
        for attempt in 0... {
            do {
                if let transport { return try await transport(type, data) }
                return try await once(type, data)
            }
            // 207: OBS is busy switching collections. Wait for it.
            catch let e as Refused where e.code == 207 && attempt < 30 && !type.hasPrefix("Start") && !type.hasPrefix("Stop") { try await Task.sleep(for: .milliseconds(300)) }
        }
        return [:]
    }
    private func once(_ type: String, _ data: [String: Any]) async throws -> [String: Any] {
        guard let s = socket else { throw CameraError("OBS isn't connected.") }
        let id = UUID().uuidString
        return try await withCheckedThrowingContinuation { c in
            waiting[id] = c
            Task {
                do { try await Self.write(s, ["op": 6, "d": ["requestType": type, "requestId": id, "requestData": data]]) }
                catch { self.waiting.removeValue(forKey: id)?.resume(throwing: error) }
            }
            Task { try? await Task.sleep(for: .seconds(12)); self.waiting.removeValue(forKey: id)?.resume(throwing: CameraError("OBS didn't answer \(type).")) }
        }
    }
}
