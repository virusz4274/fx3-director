import AVFoundation
import AppKit

/// Only explicit setup or format and colour actions may change OBS configuration.
extension OBS {
    // MARK: Scenes

    func setUp() async throws {
        try await refresh()
        let cols = try await call("GetSceneCollectionList"), profs = try await call("GetProfileList")
        let rightPlace = cols["currentSceneCollectionName"] as? String == Self.name && profs["currentProfileName"] as? String == Self.name
        if active && !rightPlace { throw CameraError("OBS is already recording or streaming with another setup. Stop that first, then connect.") }
        boundInputs = nil
        inputValues.removeAll()
        if active { return }
        guard let card = Rig.mine.card, let mic = Rig.mine.audioInput else {
            throw CameraError("Select one capture card and microphone in rig.json. A device is missing or ambiguous.")
        }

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
        try await pick(Self.camera, "device", device: card, pinned: Rig.mine.captureID)
        try await pick(Self.mic, "device_id", device: mic, pinned: Rig.mine.microphoneID)
        boundInputs = (card.uniqueID, mic.uniqueID)
        try await call("SetInputSettings", ["inputName": Self.camera, "inputSettings": ["use_preset": true, "preset": Self.hd]])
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
    /// Prefer exact platform identities. A configured ID never falls back to a name.
    private func pick(_ input: String, _ property: String, device: AVCaptureDevice, pinned: String?) async throws {
        let r = try await call("GetInputPropertiesListPropertyItems", ["inputName": input, "propertyName": property])
        let items = (r["propertyItems"] as? [[String: Any]] ?? []).filter { $0["itemEnabled"] as? Bool != false }
        let matches = items.filter { $0["itemValue"] as? String == device.uniqueID }
        let selected = matches.isEmpty && pinned == nil
            ? items.filter { $0["itemName"] as? String == device.localizedName } : matches
        guard selected.count == 1, let value = selected.first?["itemValue"] as? String, !value.isEmpty else {
            throw CameraError("The OBS input for \(input) is missing or ambiguous.")
        }
        try await call("SetInputSettings", ["inputName": input, "inputSettings": [property: value]])
        let now = try await call("GetInputSettings", ["inputName": input])["inputSettings"] as? [String: Any]
        guard now?[property] as? String == value else { throw CameraError("OBS did not confirm the selected input.") }
        inputValues[input] = (property, value)
    }

    func verifySetup() async throws {
        guard try await call("GetSceneCollectionList")["currentSceneCollectionName"] as? String == Self.name,
              try await call("GetProfileList")["currentProfileName"] as? String == Self.name else {
            throw CameraError("Select the FX3 Director profile and scene collection in OBS first.")
        }
    }

    /// Switches to a format: shape, scene and layout.
    func use(_ f: Format) async throws {
        if active, f != format { throw CameraError("Stop recording before changing format.") }
        guard isReady else { format = f; return }
        guard !active, !recordingUnknown else { return }
        try await verifySetup()
        // OBS makes the subfolder itself. Movies stays out of iCloud.
        try await call("SetProfileParameter", ["parameterCategory": "Output", "parameterName": "FilenameFormatting", "parameterValue": "\(f.folder)/%CCYY-%MM-%DD %hh-%mm-%ss"])
        let c = f.canvas
        let v = try await call("GetVideoSettings")
        if v["baseWidth"] as? Int != c.w || v["baseHeight"] as? Int != c.h {
            try await call("SetVideoSettings", ["baseWidth": c.w, "baseHeight": c.h, "outputWidth": c.w, "outputHeight": c.h, "fpsNumerator": 30, "fpsDenominator": 1])
        }
        try await call("SetCurrentProgramScene", ["sceneName": f.rawValue])
        try await place(f, Self.camera, x: 0, w: c.w, h: c.h, fill: true)
        format = f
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
}
