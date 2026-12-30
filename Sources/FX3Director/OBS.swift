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
    @Published var recording = false
    @Published var streaming = false
    @Published var seconds = 0
    @Published var format: Format = .rant
    /// Set when the app didn't ask for a stop, e.g. OBS was closed mid-recording.
    var onLost: ((String) -> Void)?

    /// Kept apart so the meters don't redraw the whole window.
    let sound = SoundLevels()
    private var peaks = (you: 0.0, them: 0.0), themLast = Date.distantPast, warned = false
    private var socket: URLSessionWebSocketTask?
    private var waiting: [String: CheckedContinuation<[String: Any], Error>] = [:]
    private var poll: Task<Void, Never>?
    private var configFile: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/obs-studio/plugin_config/obs-websocket/config.json")
    }
    var folder: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/FX3 Director") }
    var active: Bool { recording || streaming }
    var isReady: Bool { state == .ready }
    static var running: NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier: "com.obsproject.obs-studio").first }

    // MARK: Connect

    /// Opens OBS if needed, connects, and makes sure the scenes exist.
    func ensure() async throws {
        if state == .ready { return }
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
            else if !remoteControlOn { throw CameraError("OBS is open, but its remote control is off. Quit OBS, then press Connect OBS and I'll switch it on and reopen it.") }
            var last: Error = CameraError("OBS didn't answer.")
            var ok = false
            for _ in 0..<20 where !ok {
                do { try await handshake(); ok = true } catch { last = error; try await Task.sleep(for: .seconds(1)) }
            }
            guard ok else { throw CameraError("Couldn't reach OBS. Quit OBS and press Connect OBS, so remote control can be switched on. (\(last.localizedDescription))") }
            try await setUp()
            state = .ready
            watch()
            try await use(format)
            // OBS forgets this each time it opens, and Google Meet shows nothing without it. A failure here mustn't stop recording from working.
            if (try? await call("GetVirtualCamStatus"))?["outputActive"] as? Bool == false { _ = try? await call("StartVirtualCam") }
        } catch { state = .problem(error.localizedDescription); throw error }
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
        s.resume()
        let hello = try await Self.read(s)
        var id: [String: Any] = ["rpcVersion": 1, "eventSubscriptions": 1 << 16] // sound levels only
        if let a = (hello["d"] as? [String: Any])?["authentication"] as? [String: Any], let salt = a["salt"] as? String, let ch = a["challenge"] as? String {
            func h(_ t: String) -> String { Data(SHA256.hash(data: Data(t.utf8))).base64EncodedString() }
            id["authentication"] = h(h((cfg["server_password"] as? String ?? "") + salt) + ch)
        }
        try await Self.write(s, ["op": 1, "d": id])
        guard try await Self.read(s)["op"] as? Int == 2 else { throw CameraError("OBS refused the connection.") }
        socket = s
        Task { [weak self] in
            while let m = try? await Self.read(s) {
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
    private func lost(_ s: URLSessionWebSocketTask) {
        guard s === socket else { return }
        let was = active
        socket = nil; poll?.cancel(); recording = false; streaming = false; state = .off
        waiting.values.forEach { $0.resume(throwing: CameraError("OBS disconnected.")) }; waiting = [:]
        if was { onLost?("OBS closed or stopped answering while it was recording. Check OBS now.") }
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
            do { return try await once(type, data) }
            // 207: OBS is busy switching collections. Wait for it.
            catch let e as Refused where e.code == 207 && attempt < 30 { try await Task.sleep(for: .milliseconds(300)) }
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

    // MARK: Scenes

    private func setUp() async throws {
        try await refresh()
        let cols = try await call("GetSceneCollectionList"), profs = try await call("GetProfileList")
        let rightPlace = cols["currentSceneCollectionName"] as? String == Self.name && profs["currentProfileName"] as? String == Self.name
        if active && !rightPlace { throw CameraError("OBS is already recording or streaming with another setup. Stop that first, then connect.") }
        if active { return }

        if (cols["sceneCollections"] as? [String])?.contains(Self.name) != true { try await call("CreateSceneCollection", ["sceneCollectionName": Self.name]) }
        else if cols["currentSceneCollectionName"] as? String != Self.name { try await call("SetCurrentSceneCollection", ["sceneCollectionName": Self.name]) }
        try await settle { try await self.call("GetSceneCollectionList")["currentSceneCollectionName"] as? String == Self.name }
        if (profs["profiles"] as? [String])?.contains(Self.name) != true { try await call("CreateProfile", ["profileName": Self.name]) }
        else if profs["currentProfileName"] as? String != Self.name { try await call("SetCurrentProfile", ["profileName": Self.name]) }
        try await waitForProfile(Self.name)
        try await call("SetProfileParameter", ["parameterCategory": "AdvOut", "parameterName": "RecFilePath", "parameterValue": folder.path])
        if try await call("GetProfileParameter", ["parameterCategory": "Output", "parameterName": "Mode"])["parameterValue"] as? String != "Advanced" { try await writeProfile() }

        var scenes = try await names("GetSceneList", "scenes", "sceneName")
        for f in Format.allCases where !scenes.contains(f.rawValue) { try await call("CreateScene", ["sceneName": f.rawValue]) }
        scenes = try await names("GetSceneList", "scenes", "sceneName")
        let inputs = try await names("GetInputList", "inputs", "inputName")
        func add(_ name: String, _ kind: String, _ settings: [String: Any], _ to: [Format]) async throws {
            var made = inputs.contains(name)
            for f in to {
                if !made { try await call("CreateInput", ["sceneName": f.rawValue, "inputName": name, "inputKind": kind, "inputSettings": settings]); made = true }
                else if (try? await call("GetSceneItemId", ["sceneName": f.rawValue, "sourceName": name])) == nil {
                    try await call("CreateSceneItem", ["sceneName": f.rawValue, "sourceName": name])
                }
            }
        }
        try await add(Self.camera, "macos-avcapture", ["use_preset": true, "preset": Self.hd], Format.allCases)
        // Earlier versions showed the Meet window beside the person. Calls now show only the person.
        if inputs.contains("Meeting window") { _ = try? await call("RemoveInput", ["inputName": "Meeting window"]) }
        try await add(Self.mic, "coreaudio_input_capture", [:], Format.allCases)
        try await add(Self.callAudio, "sck_audio_capture", ["type": 0], [.call])
        if let card = Rig.mine.card?.localizedName { _ = try? await pick(Self.camera, "device") { $0.contains(card) } }
        _ = try? await call("SetInputSettings", ["inputName": Self.camera, "inputSettings": ["use_preset": true, "preset": Self.hd]])
        _ = try? await pick(Self.mic, "device_id") { Rig.mine.fitsMicrophone($0) }
        for (n, t) in [(Self.mic, 2), (Self.callAudio, 3)] {
            _ = try? await call("SetInputAudioTracks", ["inputName": n, "inputAudioTracks": Dictionary(uniqueKeysWithValues: (1...6).map { ("\($0)", $0 == 1 || $0 == t) })])
        }
        // A new collection comes with an empty scene called "Scene".
        if scenes.contains("Scene") { _ = try? await call("RemoveScene", ["sceneName": "Scene"]) }
    }

    /// OBS answers before it has finished switching, so check before writing: otherwise settings land in the user's own profile.
    private func settle(_ done: () async throws -> Bool) async throws {
        for _ in 0..<40 { if try await done() { return }; try await Task.sleep(for: .milliseconds(150)) }
        throw CameraError("OBS didn't switch to the FX3 Director setup. Nothing was changed.")
    }
    private func waitForProfile(_ n: String) async throws {
        try await settle { try await self.call("GetProfileList")["currentProfileName"] as? String == n }
    }
    private func writeProfile() async throws {
        let h264 = "com.apple.videotoolbox.videoencoder.ave.avc"
        // Mixed sound on track 1, mic alone on 2, the caller alone on 3. Mode goes last: it marks the job as done.
        for (cat, k, v) in [("AdvOut", "RecType", "Standard"), ("AdvOut", "RecFilePath", folder.path), ("AdvOut", "RecFormat2", "hybrid_mov"), ("AdvOut", "RecTracks", "7"),
                            ("AdvOut", "RecEncoder", h264), ("AdvOut", "Encoder", h264), ("AdvOut", "TrackIndex", "1"), ("Output", "Mode", "Advanced")] {
            try await call("SetProfileParameter", ["parameterCategory": cat, "parameterName": k, "parameterValue": v])
        }
        guard let dir = profileFolder() else { throw CameraError("Couldn't find the FX3 Director profile in OBS.") }
        for (file, rate) in [("recordEncoder.json", 20000), ("streamEncoder.json", 6000)] {
            try JSONSerialization.data(withJSONObject: ["rate_control": "CBR", "bitrate": rate, "keyint_sec": 2, "profile": "high", "bframes": true] as [String: Any]).write(to: dir.appendingPathComponent(file))
        }
        // OBS reads recording settings only when a profile loads, so step out and back in.
        if let other = (try await call("GetProfileList")["profiles"] as? [String])?.first(where: { $0 != Self.name }) {
            try await call("SetCurrentProfile", ["profileName": other]); try await waitForProfile(other)
            try await call("SetCurrentProfile", ["profileName": Self.name]); try await waitForProfile(Self.name)
        }
    }

    private func profileFolder() -> URL? {
        let base = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/obs-studio/basic/profiles")
        return try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil).first {
            (try? String(contentsOf: $0.appendingPathComponent("basic.ini"), encoding: .utf8))?.contains("Name=\(Self.name)\n") == true
        }
    }

    private var turn: [CameraColour: Bool] = [:]
    private var applyingLook: Task<Void, Error>?
    private var lookRevision = 0

    /// Serialize changes so a delayed reply from a previous camera or slider
    /// position can't re-enable its filter after the new selection.
    func use(_ g: Grade, _ a: Adjust = .none, colour: CameraColour = .sony) async throws {
        guard isReady else { return }
        lookRevision &+= 1
        let revision = lookRevision
        let update = Task { [previous = applyingLook] in
            _ = await previous?.result
            guard isReady, lookRevision == revision else { return }
            try await applyLook(g, a, colour)
        }
        applyingLook = update
        defer { if revision == lookRevision { applyingLook = nil } }
        try await update.value
    }

    static func needsLook(_ g: Grade, _ a: Adjust, colour: CameraColour) -> Bool {
        colour.needsHDMIMatch || g != .off || a != .none
    }

    private func applyLook(_ g: Grade, _ a: Adjust, _ colour: CameraColour) async throws {
        guard try await call("GetSceneCollectionList")["currentSceneCollectionName"] as? String == Self.name else {
            throw CameraError("Select the FX3 Director scene collection in OBS before changing the look.")
        }
        let has = ((try await call("GetSourceFilterList", ["sourceName": Self.camera]))["filters"] as? [[String: Any]] ?? []).contains { $0["filterName"] as? String == "Look" }
        guard Self.needsLook(g, a, colour: colour) else {
            if has { try await call("SetSourceFilterEnabled", ["sourceName": Self.camera, "filterName": "Look", "filterEnabled": false]) }
            return
        }
        var file = g.file(for: colour)
        if a == .none { try Grade.writeAll(colour: colour) } else {
            // Two files take turns, so OBS always sees a new one and never reads one that is half written.
            turn[colour, default: false].toggle()
            file = colour.looksFolder.appendingPathComponent("Corrected \(turn[colour] == true ? 1 : 2).cube")
            try FileManager.default.createDirectory(at: colour.looksFolder, withIntermediateDirectories: true)
            try g.cube(a, colour: colour).write(to: file, atomically: true, encoding: .utf8)
        }
        let s: [String: Any] = ["image_path": file.path, "clut_amount": 1.0]
        if has { try await call("SetSourceFilterSettings", ["sourceName": Self.camera, "filterName": "Look", "filterSettings": s]) }
        else { try await call("CreateSourceFilter", ["sourceName": Self.camera, "filterName": "Look", "filterKind": "clut_filter", "filterSettings": s]) }
        try await call("SetSourceFilterEnabled", ["sourceName": Self.camera, "filterName": "Look", "filterEnabled": true])
    }

    private func names(_ req: String, _ list: String, _ key: String) async throws -> [String] {
        ((try await call(req))[list] as? [[String: Any]] ?? []).compactMap { $0[key] as? String }
    }
    /// Sets a source's dropdown to the entry whose name fits. Returns that name.
    @discardableResult private func pick(_ input: String, _ property: String, _ fits: (String) -> Bool) async throws -> String? {
        let r = try await call("GetInputPropertiesListPropertyItems", ["inputName": input, "propertyName": property])
        for i in r["propertyItems"] as? [[String: Any]] ?? [] {
            guard let n = i["itemName"] as? String, fits(n), let v = i["itemValue"] else { continue }
            let now = (try await call("GetInputSettings", ["inputName": input]))["inputSettings"] as? [String: Any]
            if "\(now?[property] ?? "")" != "\(v)" { try await call("SetInputSettings", ["inputName": input, "inputSettings": [property: v]]) }
            return n
        }
        return nil
    }

    /// Switches to a format: shape, scene and layout.
    func use(_ f: Format) async throws {
        if active, f != format { throw CameraError("Stop recording before changing format.") }
        format = f
        guard isReady, !active else { return }
        // OBS makes the subfolder itself. Movies stays out of iCloud.
        try await call("SetProfileParameter", ["parameterCategory": "Output", "parameterName": "FilenameFormatting", "parameterValue": "\(f.folder)/%CCYY-%MM-%DD %hh-%mm-%ss"])
        let c = f.canvas
        let v = try await call("GetVideoSettings")
        if v["baseWidth"] as? Int != c.w || v["baseHeight"] as? Int != c.h {
            try await call("SetVideoSettings", ["baseWidth": c.w, "baseHeight": c.h, "outputWidth": c.w, "outputHeight": c.h, "fpsNumerator": 30, "fpsDenominator": 1])
        }
        try await call("SetCurrentProgramScene", ["sceneName": f.rawValue])
        try await place(f, Self.camera, x: 0, w: c.w, h: c.h, fill: true)
    }
    private func place(_ f: Format, _ src: String, x: Int, w: Int, h: Int, fill: Bool) async throws {
        let id = try await call("GetSceneItemId", ["sceneName": f.rawValue, "sourceName": src])["sceneItemId"] ?? 0
        try await call("SetSceneItemTransform", ["sceneName": f.rawValue, "sceneItemId": id, "sceneItemTransform": [
            "positionX": x, "positionY": 0, "alignment": 5, "rotation": 0, "boundsType": fill ? "OBS_BOUNDS_SCALE_OUTER" : "OBS_BOUNDS_SCALE_INNER",
            "boundsAlignment": 0, "boundsWidth": w, "boundsHeight": h, "cropToBounds": fill] as [String: Any]])
    }

    func picture(of source: String, width: Int = 960) async throws -> CGImage? {
        let r = try await call("GetSourceScreenshot", ["sourceName": source, "imageFormat": "jpg", "imageWidth": width])
        guard let s = (r["imageData"] as? String)?.split(separator: ",").last, let d = Data(base64Encoded: String(s)) else { return nil }
        return await decodeJPEG(d)
    }

    // MARK: Record

    private func refresh() async throws {
        let r = try await call("GetRecordStatus"), s = try await call("GetStreamStatus")
        recording = r["outputActive"] as? Bool ?? false
        streaming = s["outputActive"] as? Bool ?? false
        seconds = ((recording ? r : s)["outputDuration"] as? Int ?? 0) / 1000
    }
    private static let hd = "AVCaptureSessionPreset1920x1080"
    private var shapeChecked = Date.distantPast, shapeTold = false
    /// The capture card has one picture size for the whole Mac. When a call app opens it directly, OBS's picture is squeezed, so put the size back.
    private func keepShape() async throws {
        guard isReady, Date().timeIntervalSince(shapeChecked) > 5 else { return }
        shapeChecked = Date()
        guard let bad = try await badShape() else { shapeTold = false; return }
        if !active {
            for p in ["AVCaptureSessionPreset1280x720", Self.hd] {
                try await call("SetInputSettings", ["inputName": Self.camera, "inputSettings": ["use_preset": true, "preset": p]]); try await Task.sleep(for: .milliseconds(700))
            }
            try await Task.sleep(for: .seconds(1))
            if try await badShape() == nil { return }
        }
        if !shapeTold { shapeTold = true; onLost?("The picture is squeezed (\(bad)) because another app is using the camera directly. In that app, choose OBS Virtual Camera instead.") }
    }
    /// The capture card's picture size if it isn't 1920x1080. OBS can't tell: it pads a squeezed picture with black bars and still reports 1920x1080.
    func badShape() async throws -> String? {
        guard let d = Rig.mine.card else { return nil }
        let z = CMVideoFormatDescriptionGetDimensions(d.activeFormat.formatDescription)
        return z.width == 1920 && z.height == 1080 ? nil : "\(z.width)x\(z.height)"
    }
    private func watch() {
        poll?.cancel()
        poll = Task { [weak self] in
            while !Task.isCancelled { try? await self?.refresh(); self?.checkCallSound(); try? await self?.keepShape(); try? await Task.sleep(for: .seconds(1)) }
        }
    }
    /// Losing the other person's voice would ruin a call, so speak up early if nothing has come in.
    private func checkCallSound() {
        guard recording, format == .call else { warned = false; return }
        if !warned, seconds > 60, Date().timeIntervalSince(themLast) > 60 {
            warned = true
            onLost?("I haven't heard the other person for a minute. If they are talking, stop and check the Them meter moves when they speak.")
        }
    }
    func startRecording() async throws {
        if recording { return }
        if let free = try? FileManager.default.homeDirectoryForCurrentUser.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage, free < 5_000_000_000 {
            throw CameraError("Less than 5 GB is free on this Mac. Clear some space before recording.")
        }
        try await call("StartRecord")
        for _ in 0..<20 { try await refresh(); if recording { return }; try await Task.sleep(for: .milliseconds(250)) }
        throw CameraError("OBS didn't start recording. Look at OBS for a message.")
    }
    /// Returns the finished file.
    @discardableResult func stopRecording() async throws -> String? {
        guard recording else { return nil }
        let p = try await call("StopRecord")["outputPath"] as? String
        for _ in 0..<40 { try await refresh(); if !recording { return p }; try await Task.sleep(for: .milliseconds(250)) }
        throw CameraError("OBS is still recording. Press Stop Recording in OBS.")
    }
    func startStream() async throws {
        do { try await call("StartStream") } catch { throw CameraError("OBS couldn't go live. In OBS, open Settings > Stream and connect your YouTube or other account first.") }
        for _ in 0..<40 { try await refresh(); if streaming { return }; try await Task.sleep(for: .milliseconds(250)) }
        throw CameraError("OBS didn't go live. In OBS, open Settings > Stream and check your account.")
    }
    func stopStream() async throws { try await call("StopStream"); try await refresh() }
}
