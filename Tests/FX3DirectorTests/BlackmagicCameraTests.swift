import Foundation
import Testing
@testable import FX3Director

/// Exercises the real adapter, camera facade and take controls without discovery or a socket.
private actor PhoneFixture: BlackmagicChannel {
    enum Fault { case none, wrongID, lostStop, badJPEG, unconfirmedISO }
    private let fault: Fault
    private var still: Data?
    private var iso = "Auto"
    private var rolling = false
    private var permission = true
    private(set) var actions: [String] = []
    private(set) var closed = false

    init(still: Data? = nil, fault: Fault = .none) {
        self.still = still
        self.fault = fault
    }

    func monitorOnly() { permission = false }
    func finish() { closed = true }

    func exchange(_ request: Data, timeout: Duration) async throws -> Data {
        guard let msg = try JSONSerialization.jsonObject(with: request) as? [String: Any],
              let id = msg["id"] as? Int, id == actions.count + 1,
              let action = msg["action"] as? String,
              (msg["password"] != nil) == (action == "open"),
              (msg["host"] != nil) == (action == "open") else { throw BlackmagicPipeError.framing }
        actions.append(action)
        var response: [String: Any] = ["ok": true, "id": fault == .wrongID ? id + 1 : id]
        switch action {
        case "start": rolling = true
        case "stop":
            if fault == .lostStop { throw BlackmagicPipeError.closed }
            rolling = false
        case "setISO":
            if fault != .unconfirmedISO { iso = msg["value"] as? String ?? "" }
        case "frame":
            if fault == .badJPEG { response["jpeg"] = Data([1, 2]).base64EncodedString() }
            else if let still { response["jpeg"] = still.base64EncodedString(); self.still = nil }
        case "preview", "pause", "open", "status", "close": break
        default: throw BlackmagicPipeError.framing
        }
        if ["open", "status", "start", "stop", "setISO"].contains(action) {
            response["recording"] = rolling
            response["canRecord"] = permission
            // Even if a helper offers them, unrelated camera writes cannot reach the UI.
            response["rows"] = [
                ["id": "iso", "title": "ISO", "value": iso, "choices": ["Auto", "400", "0", "-4"]],
                ["id": "focus", "title": "Focus", "value": "MF", "choices": ["AF"]],
                ["id": "battery", "title": "Battery", "value": "70%", "choices": []],
                ["id": "remaining", "title": "Storage", "value": "01:02:03", "choices": []]
            ] as [[String: Any]]
        }
        return try JSONSerialization.data(withJSONObject: response)
    }
}

@MainActor struct BlackmagicCameraTests {
    private func phone(_ fixture: PhoneFixture) -> BlackmagicCamera {
        BlackmagicCamera(host: "10.254.1.2", password: "fixture", client: fixture)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw BlackmagicPipeError.timeout
    }

    /// Load the exact bundled script via the same interpreter, process and pipe used by the app.
    /// No open request is sent. A disconnected status request must fail cleanly.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BLACKMAGIC_TEST_BUNDLE"] != nil))
    func packagedHelperStartsWithoutPairing() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["BLACKMAGIC_TEST_BUNDLE"])
        let bundle = try #require(Bundle(path: path))
        let runtime = try #require(BlackmagicRuntime.locate(in: bundle))
        let client = BlackmagicPipe(python: runtime.python, script: runtime.script)
        struct Reply: Decodable { let id: Int; let ok: Bool }
        for (index, action) in ["status", "close"].enumerated() {
            let payload = try JSONSerialization.data(withJSONObject: ["id": index + 1, "action": action])
            let data = try await client.exchange(payload, timeout: .seconds(10))
            let result = try JSONDecoder().decode(Reply.self, from: data)
            #expect(result.id == index + 1 && result.ok == (action == "close"))
        }
        try await client.finish()
    }

    @Test func previewSettingsAndPhoneTake() async throws {
        let frames = FrameStore(), fixtureImage = try #require(Demo.frame(ev: 0, kelvin: 5600, tick: 0))
        let jpeg = try #require(StudioJPEG.encode(fixtureImage, width: 160))
        let fixture = PhoneFixture(still: jpeg)
        let camera = Camera(frames: frames)
        let suite = "PhoneTests.\(UUID())"
        let prefs = try #require(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            prefs.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let director = Director(camera: camera, frames: frames, defaults: prefs, directory: folder)
        await camera.select(.blackmagic, connect: false)
        #expect(camera.isPhone && !camera.isReady && !camera.showPhoneConnection)
        camera.reconnect()
        #expect(camera.showPhoneConnection && camera.tether.phase == .idle)
        camera.showPhoneConnection = false
        camera.tether.connect(.phone(phone(fixture)), demo: false)
        try await waitFor { frames.stamp != nil }
        #expect(frames.stamp?.source == .phone(camera.sessionID))
        #expect(camera.battery == 70 && camera.minutesLeft == 62)
        #expect(camera.settings.first { $0.id == "focus" }?.choices == [])
        #expect(camera.options(.iso) == ["Auto", "400"])
        let manual = try await camera.setExact(.iso, to: "400")
        #expect(manual == "400" && camera.value(.iso) == "400")
        _ = try await camera.setExact(.iso, to: "Auto")
        #expect(camera.value(.iso) == "Auto")
        #expect(RecordingBarState(director).action == "Record on phone")
        let script = Data(#"{"title":"Test","look":"","shots":[{"title":"A","line":"","framing":"","light":"","seconds":3},{"title":"B","line":"","framing":"","light":"","seconds":5}]}"#.utf8)
        director.script = try JSONDecoder().decode(Script.self, from: script)
        director.toggleRecord()
        await director.task?.value
        #expect(camera.recording && camera.options(.iso).isEmpty)
        #expect(RecordingBarState(director).action == "Stop phone")
        director.shotIndex = 1
        director.toggleRecord()
        try await waitFor { !camera.recording && !director.recorderBusy }
        #expect(!camera.recording && !camera.recordingUnknown)
        let saved = try JSONDecoder().decode(Script.self, from: Data(contentsOf: folder.appendingPathComponent("script.json")))
        #expect(saved.shots.map(\.takes) == [1, 0] && saved.selectedShotID == saved.shots[1].id)
        let actions = await fixture.actions
        #expect(!actions.contains("pause"))
        #expect(actions.filter { ["setISO", "start", "stop"].contains($0) } == ["setISO", "setISO", "start", "stop"])
        await fixture.monitorOnly()
        try await waitFor { !camera.canRecord && camera.options(.iso).isEmpty }
        #expect(camera.isReady)
        await camera.finish()
        #expect(await fixture.closed)
        #expect(frames.stamp == nil)
    }

    @Test func uncertainStopIsNeverReplayedAndReconnectionChecksTally() async throws {
        let tether = TetherController()
        let fixture = PhoneFixture(fault: .lostStop)
        tether.connect(.phone(phone(fixture)), demo: false, preview: false)
        try await waitFor { tether.phase == .ready }
        try await tether.record(true)
        do { try await tether.record(false); Issue.record("Missing stop reply accepted") } catch {}
        try await waitFor { tether.phase == .idle }
        #expect(tether.recordingUnknown && !tether.canRecord)
        let actions = await fixture.actions
        #expect(actions.filter { $0 == "stop" }.count == 1 && !actions.contains("preview"))
        let replacement = PhoneFixture()
        tether.connect(.phone(phone(replacement)), demo: false, preview: false)
        try await waitFor { tether.phase == .ready }
        #expect(!tether.recordingUnknown && tether.recordingSince == nil)
        await tether.shutdown()
        let recovery = await replacement.actions
        #expect(recovery.starts(with: ["open", "status"]) && !recovery.contains("stop"))
    }

    @Test func malformedOrStaleRepliesAreRejected() async throws {
        for fault in [PhoneFixture.Fault.wrongID, .badJPEG, .unconfirmedISO] {
            let camera = phone(PhoneFixture(fault: fault))
            do {
                try await camera.open()
                if fault == .badJPEG { try await camera.start(); _ = try await camera.next() }
                if fault == .unconfirmedISO {
                    let rows = try await camera.readings()
                    _ = try await camera.set(rows[0], to: "400")
                }
                Issue.record("Invalid response was accepted")
            } catch is TetherError {}
            try await camera.close()
        }
    }

    @Test func simulatedWorkspaceAndNonlocalHostsCannotConnect() async throws {
        let camera = Camera(frames: FrameStore(), simulatedOnly: true)
        await camera.select(.blackmagic)
        #expect(!camera.isPhone && !camera.showPhoneConnection)
        let fixture = PhoneFixture()
        let invalid = BlackmagicCamera(host: "203.0.113.1", password: "fixture", client: fixture)
        do { try await invalid.open(); Issue.record("Public address accepted") } catch is TetherError {}
        #expect(await fixture.actions.isEmpty)
        try await invalid.close()
    }
}
