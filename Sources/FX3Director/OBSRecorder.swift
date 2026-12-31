import AVFoundation

/// Recording and observation stay independent of scene provisioning.
extension OBS {
    // MARK: Record

    func refresh() async throws {
        statusRevision &+= 1
        let revision = statusRevision
        let connection = sessionID
        let r = try await call("GetRecordStatus"), s = try await call("GetStreamStatus")
        guard revision == statusRevision else { throw CancellationError() }
        guard connection == sessionID, let rolling = r["outputActive"] as? Bool, let live = s["outputActive"] as? Bool else {
            recordingUnknown = true
            throw CameraError("OBS did not confirm recording status.")
        }
        if rolling && recording, let duration = r["outputDuration"] as? Int, duration / 1000 < seconds {
            recordingSince = Date()
        }
        let duration = live ? s["outputDuration"] as? Int : nil
        if streaming, let previous = streamMilliseconds, let duration, duration < previous {
            streamRevision &+= 1
        }
        streamMilliseconds = duration
        recording = rolling
        streaming = live
        recordingUnknown = false
        seconds = ((recording ? r : s)["outputDuration"] as? Int ?? 0) / 1000
    }
    /// Warn about format changes without rewriting the selected input.
    private func checkShape() async throws {
        guard isReady, Date().timeIntervalSince(shapeChecked) > 5 else { return }
        shapeChecked = Date()
        guard let bad = try await badShape() else { shapeTold = false; return }
        if !shapeTold { shapeTold = true; onLost?("The picture is squeezed (\(bad)) because another app is using the camera directly. In that app, choose OBS Virtual Camera instead.") }
    }
    /// The capture card's picture size if it isn't 1920x1080. OBS can't tell: it pads a squeezed picture with black bars and still reports 1920x1080.
    func badShape() async throws -> String? {
        guard let d = Rig.mine.card else { return nil }
        let z = CMVideoFormatDescriptionGetDimensions(d.activeFormat.formatDescription)
        return z.width == 1920 && z.height == 1080 ? nil : "\(z.width)x\(z.height)"
    }
    func watch() {
        poll?.cancel()
        poll = Task { [weak self] in
            while !Task.isCancelled, let self {
                if !commandInFlight {
                    do { try await refresh() }
                    catch is CancellationError { continue }
                    catch { if isReady { recordingUnknown = true } }
                    checkCallSound()
                    try? await checkShape()
                }
                try? await Task.sleep(for: .seconds(1))
            }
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
    private func checkInputs() async throws {
        try await verifySetup()
        guard try await call("GetCurrentProgramScene")["currentProgramSceneName"] as? String == format.rawValue else {
            throw CameraError("Check the selected program scene in OBS before recording.")
        }
        guard let boundInputs, Rig.mine.card?.uniqueID == boundInputs.video,
              Rig.mine.audioInput?.uniqueID == boundInputs.audio else {
            throw CameraError("OBS inputs changed. Reconnect the selected devices and check the scene.")
        }
        for (input, binding) in inputValues {
            let settings = try await call("GetInputSettings", ["inputName": input])["inputSettings"] as? [String: Any]
            guard settings?[binding.key] as? String == binding.value else {
                throw CameraError("The OBS capture or microphone input changed. Check it before recording.")
            }
        }
    }

    func startRecording() async throws {
        guard !commandInFlight else { throw CameraError("Another OBS command is pending.") }
        statusRevision &+= 1
        commandKind = .recording
        commandInFlight = true
        defer { commandInFlight = false; commandKind = nil }
        if recording { return }
        if let free = try? FileManager.default.homeDirectoryForCurrentUser.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage, free < 5_000_000_000 {
            throw CameraError("Less than 5 GB is free on this Mac. Clear some space before recording.")
        }
        try await checkInputs()
        try await refresh()
        guard !recording else { throw CameraError("OBS has already started recording. Check it before continuing.") }
        recordingUnknown = true
        try await call("StartRecord")
        for _ in 0..<20 { try await refresh(); if recording { return }; try await Task.sleep(for: .milliseconds(250)) }
        throw CameraError("OBS didn't start recording. Look at OBS for a message.")
    }
    /// Returns the finished file.
    @discardableResult func stopRecording() async throws -> String? {
        guard !commandInFlight else { throw CameraError("Another OBS command is pending.") }
        statusRevision &+= 1
        commandKind = .recording
        commandInFlight = true
        defer { commandInFlight = false; commandKind = nil }
        guard recording, let began = recordingSince else { return nil }
        try await refresh()
        guard recording, began == recordingSince else {
            throw CameraError("The OBS recording changed. Check OBS before stopping.")
        }
        recordingUnknown = true
        let p = try await call("StopRecord")["outputPath"] as? String
        for _ in 0..<40 { try await refresh(); if !recording { return p }; try await Task.sleep(for: .milliseconds(250)) }
        throw CameraError("OBS is still recording. Press Stop Recording in OBS.")
    }
    struct StreamConfirmation: Equatable {
        let ending: Bool
        fileprivate let session: UUID
        fileprivate let revision: UInt64
        fileprivate let format: Format
        fileprivate let recordingSince: Date?
    }

    var streamConfirmation: StreamConfirmation? {
        guard isReady, !recordingUnknown, streaming || (format == .live && !recording) else { return nil }
        return StreamConfirmation(ending: streaming, session: sessionID, revision: streamRevision,
                                  format: format, recordingSince: recordingSince)
    }

    /// Keep the user's choice fixed even if OBS changes while the dialog is open.
    func confirmStream(_ choice: StreamConfirmation) async throws {
        func validate() throws {
            try Task.checkCancellation()
            guard streamConfirmation == choice else {
                throw CameraError("OBS status changed. Check OBS and confirm the stream action again.")
            }
        }
        guard !commandInFlight else { throw CameraError("Another OBS command is pending.") }
        try validate()
        commandKind = .stream
        commandInFlight = true
        defer { commandInFlight = false; commandKind = nil }
        try await refresh()
        try validate()
        if !choice.ending {
            try await checkInputs()
            // Input checks can span multiple requests. Re-read status before going live.
            try await refresh()
            try validate()
        }
        recordingUnknown = true
        try await call(choice.ending ? "StopStream" : "StartStream")
        for _ in 0..<40 {
            try await refresh()
            if streaming != choice.ending { return }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw CameraError(choice.ending ? "OBS still reports a live stream. Check the stream in OBS."
                                       : "OBS didn't go live. Check your account in OBS Settings > Stream.")
    }
}
