import Foundation
import Testing
@testable import FX3Director

/// Exercises the real adapter, camera facade and take controls without discovery or a socket.
private actor PhoneFixture: BlackmagicChannel {
    enum Fault { case none, wrongID, lostStop, badJPEG, unconfirmedISO }
    private let fault: Fault
    private var still: Data?
    private var iso = "Auto"
    private var rolling: Bool
    private let phoneID: UUID?
    private let expected: (String, String)?
    private var permission = true
    private var offline = false
    private(set) var actions: [String] = []
    private(set) var closed = false

    init(still: Data? = nil, fault: Fault = .none, phoneID: UUID? = nil, rolling: Bool = false,
         expected: (String, String)? = nil) {
        self.still = still
        self.fault = fault
        self.phoneID = phoneID
        self.rolling = rolling
        self.expected = expected
    }

    func monitorOnly() { permission = false }
    func dropConnection() { offline = true }
    func finish() { closed = true }

    func exchange(_ request: Data, timeout: Duration) async throws -> Data {
        guard let msg = try JSONSerialization.jsonObject(with: request) as? [String: Any],
              let id = msg["id"] as? Int, id == actions.count + 1,
              let action = msg["action"] as? String,
              (msg["password"] != nil) == (action == "open"),
              (msg["host"] != nil) == (action == "open") else { throw BlackmagicPipeError.framing }
        actions.append(action)
        if offline { throw BlackmagicPipeError.closed }
        var response: [String: Any] = ["ok": true, "id": fault == .wrongID ? id + 1 : id]
        switch action {
        case "open":
            if let expected, msg["host"] as? String != expected.0 || msg["password"] as? String != expected.1 {
                throw BlackmagicPipeError.closed
            }
            response["phoneID"] = phoneID?.uuidString
        case "start": rolling = true
        case "stop":
            if fault == .lostStop { throw BlackmagicPipeError.closed }
            rolling = false
        case "setISO":
            if fault != .unconfirmedISO { iso = msg["value"] as? String ?? "" }
        case "frame":
            if fault == .badJPEG { response["jpeg"] = Data([1, 2]).base64EncodedString() }
            else if let still { response["jpeg"] = still.base64EncodedString(); self.still = nil }
        case "preview", "pause", "status", "close": break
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

private actor TestPasswords: BlackmagicPasswordStore {
    private(set) var items: [UUID: String] = [:]
    private(set) var reads = 0
    private var denied = false
    private var delay = false
    private var blockSave = false
    private var blocked: CheckedContinuation<Void, Never>?
    func pauseSave() { blockSave = true }
    func resumeSave() {
        blockSave = false
        blocked?.resume()
        blocked = nil
    }
    func deny(_ value: Bool) { denied = value }
    func pauseRead() { delay = true }
    func password(for id: UUID) async throws -> String? {
        reads += 1
        if denied { throw BlackmagicPipeError.unavailable }
        if delay { try? await Task.sleep(for: .milliseconds(100)) }
        return items[id]
    }
    func save(_ password: String, for id: UUID) async throws {
        if denied { throw BlackmagicPipeError.unavailable }
        if blockSave { await withCheckedContinuation { blocked = $0 } }
        items[id] = password
    }
    func remove(_ id: UUID) throws {
        if denied { throw BlackmagicPipeError.unavailable }
        items[id] = nil
    }
}

@MainActor private final class PhoneSetup {
    let suite = "PhoneReconnectTests.\(UUID())"
    let keys = TestPasswords()
    let first = UUID(), second = UUID()
    let address = "10.12.13.14", secret = "synthetic-secret"
    var pending = [PhoneFixture]()
    var launches = 0
    var defaults: UserDefaults { UserDefaults(suiteName: suite)! }

    func camera() async -> Camera {
        let phones = BlackmagicPhones(defaults: defaults, passwords: keys) { [weak self] in
            guard let self else { return nil }
            launches += 1
            return pending.isEmpty ? nil : pending.removeFirst()
        }
        let camera = Camera(frames: FrameStore(), phones: phones)
        await camera.select(.blackmagic, connect: false)
        camera.wantsLiveView = false
        return camera
    }

    func pair(_ camera: Camera, fixture: PhoneFixture? = nil, remember: Bool = true) {
        pending.append(fixture ?? PhoneFixture(phoneID: first, expected: (address, secret)))
        camera.connectPhone(host: address, password: secret, title: "Desk", remember: remember, replacing: nil)
    }

    func clean() { defaults.removePersistentDomain(forName: suite) }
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

    @Test func savedPhoneReopensOfflineAndReconnectsOnceWithFreshTally() async throws {
        let f = PhoneSetup()
        defer { f.clean() }
        let original = await f.camera()
        f.pair(original)
        try await waitFor { original.isReady && !original.phoneWorking }
        let entry = try #require(original.retryPhone)
        #expect(entry.host == f.address && entry.remoteID == f.first && entry.title == "Desk")
        #expect(await f.keys.items == [entry.id: f.secret])
        let stored = try #require(f.defaults.data(forKey: "studio.blackmagic.phones.v1"))
        #expect(!String(decoding: stored, as: UTF8.self).contains(f.secret))
        await original.finish()
        let reopened = await f.camera()
        #expect(reopened.retryPhone == entry && reopened.connectTitle.contains("Desk"))
        #expect(!reopened.isReady && !reopened.showPhoneConnection && f.launches == 1)
        #expect(await f.keys.reads == 0)
        let next = PhoneFixture(phoneID: f.first, expected: (f.address, f.secret))
        f.pending = [next]
        reopened.reconnect()
        reopened.reconnect()
        try await waitFor { reopened.isReady }
        #expect(!reopened.showPhoneConnection && f.launches == 2)
        #expect(await f.keys.reads == 1)
        #expect(reopened.stableIdentity == "blackmagic.\(f.first.uuidString)")
        reopened.disconnect()
        try await waitFor { reopened.tether.phase == .idle }
        #expect(reopened.retryPhone == entry)
        let actions = await next.actions
        #expect(actions.starts(with: ["open", "status"]))
        #expect(actions.allSatisfy { ["open", "status", "close"].contains($0) })
        reopened.forgetPhone(entry)
        try await waitFor { !reopened.phoneWorking }
        #expect(await f.keys.items.isEmpty)
        let empty = await f.camera()
        #expect(empty.savedPhones.isEmpty && empty.retryPhone == nil)
        empty.reconnect()
        #expect(empty.showPhoneConnection && f.launches == 2)
    }

    @Test func failedPairingMissingIdentityAndConnectOnceNeverSavePasswords() async throws {
        let f = PhoneSetup()
        defer { f.clean() }
        let camera = await f.camera()
        f.pair(camera, fixture: PhoneFixture(fault: .wrongID, phoneID: f.first))
        try await waitFor { camera.tether.phase == .idle && camera.tether.problem != nil }
        #expect(camera.savedPhones.isEmpty)
        f.pair(camera, fixture: PhoneFixture())
        try await waitFor { camera.isReady }
        #expect(camera.phoneNotice?.contains("identifier") == true)
        await camera.tether.shutdown()
        f.pair(camera, remember: false)
        try await waitFor { camera.isReady }
        await camera.finish()
        #expect(await f.keys.items.isEmpty)
        #expect(camera.retryPhone == nil && camera.savedPhones.isEmpty)
        #expect(f.defaults.object(forKey: "studio.blackmagic.phones.v1") == nil)
    }

    @Test func droppedPreviewConnectionRetriesTheLastSelectedPhoneOnly() async throws {
        let f = PhoneSetup()
        defer { f.clean() }
        let camera = await f.camera()
        f.pair(camera)
        try await waitFor { camera.isReady && !camera.phoneWorking }
        let desk = try #require(camera.retryPhone)
        await camera.tether.shutdown()
        let address = "10.12.13.15"
        f.pending = [PhoneFixture(phoneID: f.second, expected: (address, "other"))]
        camera.connectPhone(host: address, password: "other", title: "Second", remember: true, replacing: nil)
        try await waitFor { camera.isReady && !camera.phoneWorking }
        let second = try #require(camera.retryPhone)
        #expect(camera.savedPhones == [second, desk])
        await camera.tether.shutdown()

        let selected = PhoneFixture(phoneID: f.first, expected: (f.address, f.secret))
        f.pending = [selected]
        camera.wantsLiveView = true
        camera.reconnectPhone(desk)
        try await waitFor { camera.isReady }
        await selected.dropConnection()
        try await waitFor { camera.tether.phase == .idle && camera.tether.problem != nil }
        #expect(camera.retryPhone == desk && camera.savedPhones == [desk, second])
        #expect(await f.keys.reads == 1)
        #expect(f.launches == 3)
        f.pending = [PhoneFixture(phoneID: f.first, expected: (f.address, f.secret))]
        camera.reconnect()
        try await waitFor { camera.isReady }
        #expect(!camera.showPhoneConnection)
        #expect(await f.keys.reads == 2)
        await camera.tether.shutdown()

        f.pending = [PhoneFixture(phoneID: f.second, expected: (address, "guest"))]
        camera.connectPhone(host: address, password: "guest", title: "Guest", remember: false, replacing: nil)
        try await waitFor { camera.isReady }
        await camera.tether.shutdown()
        #expect(camera.retryPhone == nil)
        camera.reconnect()
        #expect(camera.showPhoneConnection && camera.phoneToEdit == nil && f.launches == 5)
        #expect(await f.keys.items == [desk.id: f.secret, second.id: "other"])
        let reopened = await f.camera()
        #expect(reopened.savedPhones == [desk, second] && reopened.retryPhone == desk)

        // An offline second phone must remain the retry target after a failed attempt.
        f.pending = [PhoneFixture(fault: .wrongID)]
        reopened.reconnectPhone(second)
        try await waitFor { f.launches == 6 && reopened.tether.phase == .idle }
        #expect(reopened.retryPhone == second && reopened.savedPhones == [desk, second])
        f.pending = [PhoneFixture(phoneID: f.second, expected: (address, "other"))]
        reopened.reconnect()
        try await waitFor { reopened.isReady }
        #expect(reopened.savedPhones == [second, desk])
        await reopened.finish()
    }

    @Test func quittingWaitsForASaveAndAStaleUpdatePreservesTheOriginalPassword() async throws {
        let f = PhoneSetup()
        defer { f.clean() }
        let first = await f.camera()
        await f.keys.pauseSave()
        f.pair(first)
        try await waitFor { first.isReady && first.phoneWorking }
        let quit = Task { await first.finish() }
        try await waitFor { first.tether.phase == .idle }
        await f.keys.resumeSave()
        await quit.value
        let reopened = await f.camera()
        let phone = try #require(reopened.retryPhone)
        #expect(await f.keys.items == [phone.id: f.secret])

        await f.keys.pauseSave()
        f.pending = [PhoneFixture(phoneID: f.first)]
        reopened.connectPhone(host: f.address, password: "replacement", title: "New", remember: true, replacing: phone)
        try await waitFor { reopened.isReady && reopened.phoneWorking }
        let other = SavedBlackmagicPhone(id: UUID(), host: "10.12.13.15", title: "Other", remoteID: f.second)
        let newer = try JSONEncoder().encode([other, phone])
        f.defaults.set(newer, forKey: "studio.blackmagic.phones.v1")
        await f.keys.resumeSave()
        await reopened.finish()
        #expect(reopened.phoneStorageProblem != nil)
        #expect(f.defaults.data(forKey: "studio.blackmagic.phones.v1") == newer)
        #expect(await f.keys.items == [phone.id: f.secret])
    }

    @Test func statusLossInStandbyRequiresAFreshReadingFromThatPhone() async throws {
        let f = PhoneSetup()
        defer { f.clean() }
        let camera = await f.camera()
        let first = PhoneFixture(phoneID: f.first)
        f.pair(camera, fixture: first)
        try await waitFor { camera.isReady && !camera.phoneWorking }
        let phone = try #require(camera.retryPhone)
        await first.dropConnection()
        try await waitFor { camera.tether.phase == .idle }
        #expect(camera.recordingUnknown && camera.retryPhone == phone)
        camera.forgetPhone(phone)
        #expect(!camera.phoneWorking && camera.savedPhones == [phone])
        let missing = PhoneFixture()
        f.pending = [missing]
        camera.reconnect()
        try await waitFor { f.launches == 2 && camera.tether.phase == .idle }
        #expect(camera.recordingUnknown && camera.retryPhone == phone)
        #expect(await missing.actions == ["open", "close"])
        f.pending = [PhoneFixture(phoneID: f.first)]
        camera.reconnect()
        try await waitFor { camera.isReady }
        #expect(!camera.recordingUnknown && !camera.recording)
        await camera.finish()
    }

    @Test func missingPasswordKeepsTheSelectedPhoneReadyForReentry() async throws {
        let f = PhoneSetup()
        defer { f.clean() }
        let camera = await f.camera()
        f.pair(camera)
        try await waitFor { camera.isReady && !camera.phoneWorking }
        let desk = try #require(camera.retryPhone)
        await camera.tether.shutdown()
        try await f.keys.remove(desk.id)
        camera.choosePhone()
        camera.reconnectPhone(desk)
        try await waitFor { !camera.phoneWorking }
        #expect(camera.showPhoneConnection && camera.phoneToEdit == desk)
        #expect(camera.savedPhones == [desk] && camera.phoneNotice != nil && f.launches == 1)
        #expect(await f.keys.reads == 1)
    }

    @Test func uncertainPhoneStopRejectsAnotherDeviceAndNeverReplaysCommands() async throws {
        let f = PhoneSetup()
        defer { f.clean() }
        let camera = await f.camera()
        let first = PhoneFixture(fault: .lostStop, phoneID: f.first)
        f.pair(camera, fixture: first)
        try await waitFor { camera.isReady && !camera.phoneWorking }
        let saved = try #require(camera.retryPhone)
        try await camera.startRecording()
        await #expect(throws: (any Error).self) { try await camera.stopRecording() }
        try await waitFor { camera.tether.phase == .idle }
        #expect(camera.recordingUnknown && camera.retryPhone == saved)
        let other = PhoneFixture(phoneID: f.second)
        f.pending = [other]
        camera.reconnect()
        try await waitFor { f.launches == 2 && camera.tether.phase == .idle }
        #expect(camera.recordingUnknown && !camera.isReady && !camera.canRecord)
        #expect(await other.actions == ["open", "close"])
        #expect(camera.savedPhones == [saved])
        let same = PhoneFixture(phoneID: f.first, rolling: true)
        f.pending = [same]
        camera.reconnect()
        try await waitFor { camera.isReady }
        #expect(camera.recording && !camera.recordingUnknown)
        #expect(await first.actions.filter { $0 == "stop" }.count == 1)
        await camera.finish()
        #expect(await same.actions.allSatisfy { ["open", "status", "close"].contains($0) })
    }

    @Test func keychainFailureOffersFreshEntryAndBadUpdateKeepsWorkingDetails() async throws {
        let f = PhoneSetup()
        defer { f.clean() }
        let camera = await f.camera()
        f.pair(camera)
        try await waitFor { camera.isReady && !camera.phoneWorking }
        let old = try #require(camera.retryPhone)
        await camera.tether.shutdown()
        await f.keys.deny(true)
        camera.reconnect()
        try await waitFor { camera.showPhoneConnection }
        #expect(camera.phoneToEdit == old && camera.phoneNotice != nil && f.launches == 1)
        camera.forgetPhone(old)
        try await waitFor { !camera.phoneWorking }
        #expect(camera.savedPhones == [old])
        camera.showPhoneConnection = false
        let moved = "10.12.13.15"
        func update(_ id: UUID) {
            f.pending = [PhoneFixture(phoneID: id, expected: (moved, "new"))]
            camera.connectPhone(host: moved, password: "new", title: "Wide", remember: true, replacing: old)
        }
        update(f.first)
        try await waitFor { camera.isReady && !camera.phoneWorking }
        #expect(camera.phoneNotice?.contains("Keychain") == true && camera.savedPhones == [old])
        await camera.tether.shutdown()
        await f.keys.deny(false)
        update(f.second)
        try await waitFor { camera.tether.phase == .idle }
        #expect(camera.savedPhones == [old])
        #expect(await f.keys.items == [old.id: f.secret])
        update(f.first)
        try await waitFor { camera.isReady && !camera.phoneWorking }
        await camera.finish()
        let next = await f.camera()
        let updated = try #require(next.retryPhone)
        #expect(updated.id != old.id)
        #expect(next.savedPhones == [SavedBlackmagicPhone(id: updated.id, host: moved, title: "Wide", remoteID: f.first)])
        #expect(await f.keys.items == [updated.id: "new"])
    }

    @Test func stalePhoneListAndCancelledKeychainReadCannotStartAConnection() async throws {
        let f = PhoneSetup()
        defer { f.clean() }
        let camera = await f.camera()
        f.pair(camera)
        try await waitFor { camera.isReady && !camera.phoneWorking }
        await camera.tether.shutdown()
        await f.keys.pauseRead()
        camera.reconnect()
        camera.disconnect()
        try await waitFor { !camera.phoneWorking }
        #expect(f.launches == 1 && !camera.showPhoneConnection)
        let invalid = Data("bad".utf8)
        f.defaults.set(invalid, forKey: "studio.blackmagic.phones.v1")
        camera.reconnect()
        try await waitFor { !camera.phoneWorking }
        #expect(f.launches == 1 && camera.phoneStorageProblem != nil)
        let fresh = await f.camera()
        #expect(fresh.savedPhones.isEmpty && fresh.phoneStorageProblem != nil)
        #expect(f.defaults.data(forKey: "studio.blackmagic.phones.v1") == invalid)
    }
}
