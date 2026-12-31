import Foundation
import Testing
@testable import FX3Director

/// Exercises the real adapter, camera facade and take controls without discovery or a socket.
private actor PhoneFixture: BlackmagicChannel {
    enum Fault { case none, wrongID, lostStop, lostFrame, badJPEG, unconfirmedISO }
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
            if fault == .lostFrame { offline = true; throw BlackmagicPipeError.closed }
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

private struct StoredPhone: Codable, Equatable {
    let phone: SavedBlackmagicPhone
    let password: String?
}

@MainActor private final class PhoneSetup {
    let suite = "PhoneReconnectTests.\(UUID())"
    let legacyKey = "studio.blackmagic.phones.v1"
    let key = "studio.blackmagic.phones.v2"
    let first = UUID(), second = UUID()
    let address = "10.12.13.14", secret = "synthetic-secret"
    var pending = [PhoneFixture]()
    var launches = 0
    var defaults: UserDefaults { UserDefaults(suiteName: suite)! }

    func records() throws -> [StoredPhone] {
        let data = try #require(defaults.data(forKey: key))
        return try JSONDecoder().decode([StoredPhone].self, from: data)
    }

    func camera() async -> Camera {
        let phones = BlackmagicPhones(defaults: defaults) { [weak self] in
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
        let home = try BlackmagicTestHome()
        try await home.withPipe(python: runtime.python, script: runtime.script) { client in
            struct Reply: Decodable { let id: Int; let ok: Bool }
            for (index, action) in ["status", "close"].enumerated() {
                let payload = try JSONSerialization.data(withJSONObject: ["id": index + 1, "action": action])
                let data = try await client.exchange(payload, timeout: .seconds(10))
                let result = try JSONDecoder().decode(Reply.self, from: data)
                #expect(result.id == index + 1 && result.ok == (action == "close"))
            }
        }
    }

    @Test func previewSettingsAndPhoneTake() async throws {
        let frames = FrameStore(), fixtureImage = try #require(Demo.frame(ev: 0, kelvin: 5600, tick: 0))
        let jpeg = try #require(StudioJPEG.encode(fixtureImage, width: 160))
        let fixture = PhoneFixture(still: jpeg)
        let camera = Camera(frames: frames)
        let suite = "PhoneTests.\(UUID())"
        let prefs = try #require(UserDefaults(suiteName: suite))
        let folder = TestScratch.parent.appendingPathComponent(UUID().uuidString)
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
        try await waitFor { original.isReady }
        let entry = try #require(original.retryPhone)
        #expect(entry.host == f.address && entry.remoteID == f.first && entry.title == "Desk")
        #expect(try f.records() == [StoredPhone(phone: entry, password: f.secret)])
        #expect(original.phoneNotice?.contains(f.secret) == false)
        #expect(!String(decoding: try JSONEncoder().encode(original.savedPhones), as: UTF8.self).contains(f.secret))
        await original.finish()
        let reopened = await f.camera()
        #expect(reopened.retryPhone == entry && reopened.connectTitle.contains("Desk"))
        #expect(!reopened.isReady && !reopened.showPhoneConnection && f.launches == 1)
        let next = PhoneFixture(phoneID: f.first, expected: (f.address, f.secret))
        f.pending = [next]
        reopened.reconnect()
        reopened.reconnect()
        try await waitFor { reopened.isReady }
        #expect(!reopened.showPhoneConnection && f.launches == 2)
        #expect(reopened.stableIdentity == "blackmagic.\(f.first.uuidString)")
        reopened.disconnect()
        try await waitFor { reopened.tether.phase == .idle }
        #expect(reopened.retryPhone == entry)
        let actions = await next.actions
        #expect(actions.starts(with: ["open", "status"]))
        #expect(actions.allSatisfy { ["open", "status", "close"].contains($0) })
        reopened.forgetPhone(entry)
        if let remaining = f.defaults.data(forKey: f.key) {
            #expect(try JSONDecoder().decode([StoredPhone].self, from: remaining).isEmpty)
            #expect(!String(decoding: remaining, as: UTF8.self).contains(f.secret))
        }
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
        #expect(camera.retryPhone == nil && camera.savedPhones.isEmpty)
        #expect(f.defaults.object(forKey: f.key) == nil)
        #expect(f.defaults.object(forKey: f.legacyKey) == nil)
    }

    @Test func droppedPreviewConnectionRetriesTheLastSelectedPhoneOnly() async throws {
        let f = PhoneSetup()
        defer { f.clean() }
        let camera = await f.camera()
        f.pair(camera)
        try await waitFor { camera.isReady }
        let desk = try #require(camera.retryPhone)
        await camera.tether.shutdown()
        let address = "10.12.13.15"
        f.pending = [PhoneFixture(phoneID: f.second, expected: (address, "other"))]
        camera.connectPhone(host: address, password: "other", title: "Second", remember: true, replacing: nil)
        try await waitFor { camera.isReady }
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
        #expect(f.launches == 3)
        f.pending = [PhoneFixture(phoneID: f.first, expected: (f.address, f.secret))]
        camera.reconnect()
        try await waitFor { camera.isReady }
        #expect(!camera.showPhoneConnection)
        await camera.tether.shutdown()

        let beforeGuest = try #require(f.defaults.data(forKey: f.key))
        f.pending = [PhoneFixture(phoneID: f.second, expected: (address, "guest"))]
        camera.connectPhone(host: address, password: "guest", title: "Guest", remember: false, replacing: nil)
        try await waitFor { camera.isReady }
        await camera.tether.shutdown()
        #expect(camera.retryPhone == nil)
        camera.reconnect()
        #expect(camera.showPhoneConnection && camera.phoneToEdit == nil && f.launches == 5)
        #expect(f.defaults.data(forKey: f.key) == beforeGuest)
        #expect(try f.records() == [StoredPhone(phone: desk, password: f.secret),
                                    StoredPhone(phone: second, password: "other")])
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

    @Test func failedNewPhoneDoesNotRetryThePreviousPhone() async throws {
        let f = PhoneSetup()
        defer { f.clean() }
        let camera = await f.camera()
        f.pair(camera)
        try await waitFor { camera.isReady }
        let original = try #require(camera.retryPhone)
        await camera.tether.shutdown()
        let other = "10.12.13.15"
        f.pending = [PhoneFixture(phoneID: f.second, expected: (other, "correct"))]
        camera.connectPhone(host: other, password: "wrong", title: "Wide", remember: true, replacing: nil)
        try await waitFor { camera.tether.phase == .idle && camera.tether.problem != nil }
        #expect(camera.savedPhones == [original] && camera.retryPhone == nil)
        camera.reconnect()
        #expect(camera.showPhoneConnection && f.launches == 2)
        let retry = BlackmagicConnectionDraft(saved: camera.savedPhones, retry: camera.phoneRetryForm)
        #expect(retry.method == .manual && retry.address == other && retry.name == "Wide" && retry.password.isEmpty)
        #expect(try f.records() == [StoredPhone(phone: original, password: f.secret)])
    }

    @Test func guestAtSavedAddressBlocksPasswordReuseForThisSessionOnly() async throws {
        let f = PhoneSetup()
        defer { f.clean() }
        let camera = await f.camera()
        f.pair(camera)
        try await waitFor { camera.isReady }
        let saved = try #require(camera.retryPhone)
        await camera.tether.shutdown()
        let before = try #require(f.defaults.data(forKey: f.key))
        f.pending = [PhoneFixture(phoneID: f.second, expected: (f.address, "guest"))]
        camera.connectPhone(host: f.address, password: "guest", title: "Guest", remember: false, replacing: nil)
        try await waitFor { camera.isReady }
        await camera.tether.shutdown()
        let row = try #require(camera.savedPhones.first)
        #expect(row.id == saved.id && row.host == nil)
        camera.reconnectPhone(row)
        #expect(f.launches == 2 && camera.phoneToEdit == row)
        #expect(f.defaults.data(forKey: f.key) == before)
        let reopened = await f.camera()
        #expect(reopened.savedPhones == [saved])
        camera.forgetPhone(row)
        #expect(try f.records().isEmpty)
    }

    @Test func swappedAddressesPreserveBothPhonesWithoutReusingAReassignedAddress() async throws {
        let f = PhoneSetup()
        defer { f.clean() }
        let camera = await f.camera()
        f.pair(camera)
        try await waitFor { camera.isReady }
        let desk = try #require(camera.retryPhone)
        await camera.tether.shutdown()
        let other = "10.12.13.15"
        f.pending = [PhoneFixture(phoneID: f.second, expected: (other, "second"))]
        camera.connectPhone(host: other, password: "second", title: "Wide", remember: true, replacing: nil)
        try await waitFor { camera.isReady }
        let wide = try #require(camera.retryPhone)
        await camera.tether.shutdown()

        f.pending = [PhoneFixture(phoneID: f.first, expected: (other, "new"))]
        camera.connectPhone(host: other, password: "new", title: "Desk", remember: true, replacing: desk)
        try await waitFor { camera.isReady }
        await camera.finish()
        let reopened = await f.camera()
        let moved = try #require(reopened.retryPhone)
        #expect(moved.id == desk.id && moved.host == other)
        let displaced = try #require(reopened.savedPhones.first { $0.id == wide.id })
        #expect(displaced.host == nil)
        #expect(try f.records() == [StoredPhone(phone: moved, password: "new"),
                                    StoredPhone(phone: displaced, password: "second")])
        reopened.reconnectPhone(displaced)
        #expect(f.launches == 3 && reopened.phoneToEdit == displaced && reopened.showPhoneConnection)
        reopened.showPhoneConnection = false
        f.pending = [PhoneFixture(phoneID: f.second, expected: (f.address, "second"))]
        reopened.connectPhone(host: f.address, password: "second", title: "Wide", remember: true, replacing: displaced)
        try await waitFor { reopened.isReady }
        await reopened.finish()
        let final = await f.camera()
        #expect(final.savedPhones.map(\.id) == [wide.id, desk.id])
        #expect(final.savedPhones.map(\.host) == [f.address, other])
        f.pending = [PhoneFixture(phoneID: f.second, expected: (f.address, "second"))]
        final.reconnect()
        try await waitFor { final.isReady }
        await final.finish()
    }

    @Test func rediscoveredPhoneRetainsItsNameAndDuplicateMenuTitlesIncludeTheAddress() async throws {
        let f = PhoneSetup()
        defer { f.clean() }
        let camera = await f.camera()
        f.pair(camera)
        try await waitFor { camera.isReady }
        let desk = try #require(camera.retryPhone)
        await camera.tether.shutdown()
        let other = "10.12.13.15", moved = "10.12.13.16"
        f.pending = [PhoneFixture(phoneID: f.second, expected: (other, "other"))]
        camera.connectPhone(host: other, password: "other", title: "Desk", remember: true, replacing: nil)
        try await waitFor { camera.isReady }
        #expect(camera.connectTitle.contains(other))
        await camera.tether.shutdown()
        f.pending = [PhoneFixture(phoneID: f.first, expected: (moved, "updated"))]
        camera.connectPhone(host: moved, password: "updated", title: "Blackmagic Camera", automaticTitle: true,
                            remember: true, replacing: nil)
        try await waitFor { camera.isReady }
        await camera.finish()
        let reopened = await f.camera()
        let updated = try #require(reopened.retryPhone)
        #expect(updated.id == desk.id && updated.host == moved && updated.title == "Desk")
        #expect(reopened.connectTitle.contains(moved))
        #expect(try f.records().map(\.password) == ["updated", "other"])
    }

    @Test func frameLossRequiresStatusFromTheOriginalPhone() async throws {
        let f = PhoneSetup()
        defer { f.clean() }
        let camera = await f.camera()
        camera.wantsLiveView = true
        let drop = PhoneFixture(fault: .lostFrame, phoneID: f.first)
        f.pair(camera, fixture: drop)
        try await waitFor { camera.tether.phase == .idle && camera.tether.problem != nil }
        let saved = try #require(camera.retryPhone)
        #expect(await drop.actions.contains("frame"))
        #expect(camera.recordingUnknown)
        camera.forgetPhone(saved)
        try #require(camera.savedPhones == [saved])
        await camera.select(.fuji, connect: false)
        #expect(camera.isPhone)
        camera.wantsLiveView = false
        let same = PhoneFixture(phoneID: f.first)
        f.pending = [same]
        camera.reconnect()
        try await waitFor { camera.isReady }
        #expect(!camera.recordingUnknown)
        await camera.finish()
        #expect(await same.actions.starts(with: ["open", "status"]))
        #expect(await same.actions.allSatisfy { ["open", "status", "close"].contains($0) })
    }

    @Test func badPreviewWithConfirmedStandbyDoesNotLockPhoneSelection() async throws {
        let f = PhoneSetup()
        defer { f.clean() }
        let camera = await f.camera()
        camera.wantsLiveView = true
        let fixture = PhoneFixture(fault: .badJPEG, phoneID: f.first)
        f.pair(camera, fixture: fixture)
        try await waitFor { camera.tether.phase == .idle && camera.tether.problem != nil }
        let actions = await fixture.actions
        #expect(actions.suffix(4) == ["frame", "status", "pause", "close"])
        #expect(!camera.recordingUnknown)
        await camera.select(.fuji, connect: false)
        #expect(camera.isFuji)
    }

    @Test func passwordChangedElsewhereDuringPairingIsNotOverwritten() async throws {
        let f = PhoneSetup()
        defer { f.clean() }
        let camera = await f.camera()
        f.pair(camera)
        try await waitFor { camera.isReady }
        let phone = try #require(camera.retryPhone)
        await camera.tether.shutdown()

        let newer = try JSONEncoder().encode([StoredPhone(phone: phone, password: "newer")])
        let host = try #require(phone.host)
        f.pending = [PhoneFixture(phoneID: f.first, expected: (host, "replacement"))]
        camera.connectPhone(host: host, password: "replacement", title: phone.title,
                            remember: true, replacing: phone)
        // The main actor hasn't yielded to the new connection yet. Only the password changes.
        #expect(camera.tether.phase == .connecting)
        f.defaults.set(newer, forKey: f.key)
        try await waitFor { camera.isReady }
        #expect(camera.phoneStorageProblem != nil)
        await camera.finish()
        camera.forgetPhone(phone)
        #expect(f.defaults.data(forKey: f.key) == newer)
        let reopened = await f.camera()
        f.pending = [PhoneFixture(phoneID: f.first, expected: (host, "newer"))]
        reopened.reconnect()
        try await waitFor { reopened.isReady }
        await reopened.finish()
    }

    @Test func reconnectDuringPromptingPreservesReaderAndStudioProgress() async throws {
        let f = PhoneSetup()
        let folder = TestScratch.parent.appendingPathComponent(UUID().uuidString)
        var readers: [PrompterSession] = []
        defer {
            f.clean()
            if readers.allSatisfy(\.settingsWritesAreIdleForTesting) {
                try? FileManager.default.removeItem(at: folder)
            }
        }
        let lamp = LEDLYDDevice(id: UUID(), name: "LTF_MWRGB")
        f.defaults.set(try JSONEncoder().encode([lamp]), forKey: "LEDLYD.devices.v1")
        let camera = await f.camera()
        let director = Director(camera: camera, frames: camera.frames, defaults: f.defaults, directory: folder)
        let script = #"{"title":"Test","look":"","shots":[{"title":"A","line":"Original","framing":"","light":"","seconds":3,"takes":2,"good":true}]}"#
        director.script = try JSONDecoder().decode(Script.self, from: Data(script.utf8))
        let file = folder.appendingPathComponent("script.json")
        let original = try Data(contentsOf: file)
        let first = PhoneFixture(phoneID: f.first)
        f.pair(camera, fixture: first)
        try await waitFor { camera.isReady }
        let reader = PrompterSession(director: director, directory: folder)
        readers.append(reader)
        reader.choose(.overlay)
        reader.layout = PrompterLayout(size: 40, mirrored: true)
        reader.savePreset("Studio")
        reader.microphoneID = "fixture"
        reader.draft = "[CUE]\nRehearsal only\n[SCRIPT]\nContinue reading."
        reader.start()
        reader.play()
        let held = try #require(reader.frame)
        await first.dropConnection()
        try await waitFor { camera.tether.phase == .idle }
        try #require(camera.recordingUnknown && camera.retryPhone?.remoteID == f.first)
        let same = PhoneFixture(phoneID: f.first, expected: (f.address, f.secret))
        f.pending = [same]
        camera.reconnect()
        try await waitFor { camera.isReady }
        #expect(reader.frame == held && reader.destination == .overlay && director.prompting)
        #expect(!camera.showPhoneConnection && !camera.recordingUnknown)
        reader.end()
        await camera.finish()
        #expect(await same.actions.filter { $0 != "status" } == ["open", "close"])
        #expect(try Data(contentsOf: file) == original)

        await reader.waitForSettingsWrites()
        let reopened = await f.camera()
        let fresh = Director(camera: reopened, frames: reopened.frames, defaults: f.defaults, directory: folder)
        let next = PrompterSession(director: fresh, directory: folder)
        readers.append(next)
        #expect(next.draft.isEmpty && next.presetNames == ["Studio"] && next.microphoneID == "fixture")
        next.choose(.overlay)
        #expect(next.layout == PrompterLayout(size: 40, mirrored: true))
        #expect(fresh.shot?.takes == 2 && fresh.shot?.good == true && fresh.shot?.line == "Original")
        #expect(fresh.lighting.ledlyd.selected?.device == lamp && fresh.lighting.ledlyd.selected?.phase == .idle)
        #expect(reopened.retryPhone?.remoteID == f.first && !reopened.isReady && f.launches == 2)
        await reopened.finish()
        await next.waitForSettingsWrites()
    }

    @Test func statusLossInStandbyRequiresAFreshReadingFromThatPhone() async throws {
        let f = PhoneSetup()
        defer { f.clean() }
        let camera = await f.camera()
        let first = PhoneFixture(phoneID: f.first)
        f.pair(camera, fixture: first)
        try await waitFor { camera.isReady }
        let phone = try #require(camera.retryPhone)
        await first.dropConnection()
        try await waitFor { camera.tether.phase == .idle }
        #expect(camera.recordingUnknown && camera.retryPhone == phone)
        camera.forgetPhone(phone)
        #expect(camera.savedPhones == [phone])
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

    @Test func legacyPhonesRequireReentryAndMigrateOnlyAfterVerifiedSave() async throws {
        let f = PhoneSetup()
        defer { f.clean() }
        let desk = SavedBlackmagicPhone(id: UUID(), host: f.address, title: "Desk", remoteID: f.first)
        let second = SavedBlackmagicPhone(id: UUID(), host: "10.12.13.15", title: "Other", remoteID: f.second)
        let legacy = try JSONEncoder().encode([desk, second])
        f.defaults.set(legacy, forKey: f.legacyKey)
        let camera = await f.camera()
        #expect(camera.savedPhones == [desk, second])
        camera.reconnectPhone(desk)
        #expect(camera.showPhoneConnection && camera.phoneToEdit == desk && f.launches == 0)
        camera.showPhoneConnection = false
        #expect(f.defaults.data(forKey: f.legacyKey) == legacy && f.defaults.object(forKey: f.key) == nil)

        func connect(_ id: UUID, remember: Bool, replacing row: SavedBlackmagicPhone) {
            f.pending = [PhoneFixture(phoneID: id, expected: (f.address, f.secret))]
            camera.connectPhone(host: f.address, password: f.secret, title: desk.title,
                                remember: remember, replacing: row)
        }
        connect(f.first, remember: false, replacing: desk)
        try await waitFor { camera.isReady }
        await camera.tether.shutdown()
        #expect(f.defaults.data(forKey: f.legacyKey) == legacy && f.defaults.object(forKey: f.key) == nil)
        connect(f.second, remember: true, replacing: desk)
        try await waitFor { camera.tether.phase == .idle && camera.tether.problem != nil }
        #expect(f.defaults.data(forKey: f.legacyKey) == legacy && f.defaults.object(forKey: f.key) == nil)
        camera.reconnect()
        let updatedRow = try #require(camera.phoneToEdit)
        #expect(updatedRow.id == desk.id && updatedRow.host == nil && f.launches == 2)
        camera.showPhoneConnection = false
        connect(f.first, remember: true, replacing: updatedRow)
        try await waitFor { camera.isReady }
        await camera.finish()
        #expect(f.defaults.object(forKey: f.legacyKey) == nil)
        #expect(try f.records() == [StoredPhone(phone: desk, password: f.secret),
                                    StoredPhone(phone: second, password: nil)])
        let reopened = await f.camera()
        #expect(reopened.savedPhones == [desk, second])
        reopened.reconnectPhone(second)
        #expect(reopened.showPhoneConnection && reopened.phoneToEdit == second && f.launches == 3)
        reopened.showPhoneConnection = false
        reopened.forgetPhone(desk)
        #expect(try f.records() == [StoredPhone(phone: second, password: nil)])
        let fresh = await f.camera()
        #expect(fresh.savedPhones == [second])
    }

    @Test func wrongPhoneAtSavedAddressRequiresCorrectionBeforeRetry() async throws {
        let f = PhoneSetup()
        defer { f.clean() }
        let camera = await f.camera()
        f.pair(camera)
        try await waitFor { camera.isReady }
        let saved = try #require(camera.retryPhone)
        await camera.tether.shutdown()
        let bytes = try #require(f.defaults.data(forKey: f.key))
        let wrong = PhoneFixture(phoneID: f.second)
        f.pending = [wrong]
        camera.reconnect()
        try await waitFor { camera.tether.phase == .idle && camera.tether.problem != nil }
        #expect(await wrong.actions == ["open", "close"])
        camera.reconnect()
        #expect(f.launches == 2 && camera.showPhoneConnection)
        let row = try #require(camera.phoneToEdit)
        #expect(row.id == saved.id && row.host == nil && row.remoteID == f.first)
        let draft = BlackmagicConnectionDraft(saved: camera.savedPhones, editing: row, retry: camera.phoneRetryForm)
        #expect(draft.address.isEmpty && draft.password.isEmpty && draft.name == saved.title)
        #expect(f.defaults.data(forKey: f.key) == bytes)
        camera.showPhoneConnection = false

        let corrected = "10.12.13.17"
        f.pending = [PhoneFixture(phoneID: f.first, expected: (corrected, "fresh"))]
        camera.connectPhone(host: corrected, password: "fresh", title: saved.title, remember: true, replacing: row)
        try await waitFor { camera.isReady }
        await camera.finish()
        let reopened = await f.camera()
        #expect(reopened.retryPhone?.id == saved.id && reopened.retryPhone?.host == corrected)
        #expect(try f.records().map(\.password) == ["fresh"])
    }

    @Test func uncertainPhoneStopRejectsAnotherDeviceAndNeverReplaysCommands() async throws {
        let f = PhoneSetup()
        defer { f.clean() }
        let camera = await f.camera()
        let first = PhoneFixture(fault: .lostStop, phoneID: f.first)
        f.pair(camera, fixture: first)
        try await waitFor { camera.isReady }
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
        camera.reconnect()
        #expect(camera.showPhoneConnection && camera.recordingUnknown && f.launches == 2)
        let original = try #require(camera.phoneToEdit)
        #expect(original.id == saved.id && original.host == nil)
        camera.showPhoneConnection = false
        let same = PhoneFixture(phoneID: f.first, rolling: true)
        f.pending = [same]
        camera.connectPhone(host: "10.12.13.17", password: f.secret, title: original.title,
                            remember: true, replacing: original)
        try await waitFor { camera.isReady }
        #expect(camera.recording && !camera.recordingUnknown)
        #expect(await first.actions.filter { $0 == "stop" }.count == 1)
        await camera.finish()
        #expect(await same.actions.allSatisfy { ["open", "status", "close"].contains($0) })
    }

    @Test func verifiedUpdateRetainsIDAndNewPasswordAcrossRelaunch() async throws {
        let f = PhoneSetup()
        defer { f.clean() }
        let camera = await f.camera()
        f.pair(camera)
        try await waitFor { camera.isReady }
        let old = try #require(camera.retryPhone)
        await camera.tether.shutdown()
        let stored = try #require(f.defaults.data(forKey: f.key))
        let moved = "10.12.13.15"
        func update(_ id: UUID, password: String) {
            f.pending = [PhoneFixture(phoneID: id, expected: (moved, "new"))]
            camera.connectPhone(host: moved, password: password, title: "Wide", remember: true, replacing: old)
        }
        update(f.first, password: "wrong")
        try await waitFor { camera.tether.phase == .idle && camera.tether.problem != nil }
        #expect(camera.savedPhones == [old] && f.defaults.data(forKey: f.key) == stored)
        camera.reconnect()
        #expect(camera.showPhoneConnection && camera.phoneToEdit == old && f.launches == 2)
        let retry = BlackmagicConnectionDraft(saved: camera.savedPhones, editing: camera.phoneToEdit,
                                              retry: camera.phoneRetryForm)
        #expect(retry.replacing == old && retry.address == moved && retry.name == "Wide" && retry.password.isEmpty)
        camera.showPhoneConnection = false
        update(f.second, password: "new")
        try await waitFor { camera.tether.phase == .idle && camera.tether.problem != nil }
        #expect(camera.savedPhones == [old] && f.defaults.data(forKey: f.key) == stored)

        update(f.first, password: "new")
        try await waitFor { camera.isReady }
        await camera.finish()
        let next = await f.camera()
        let updated = SavedBlackmagicPhone(id: old.id, host: moved, title: "Wide", remoteID: f.first)
        #expect(next.savedPhones == [updated] && next.retryPhone == updated)
        #expect(try f.records() == [StoredPhone(phone: updated, password: "new")])
        f.pending = [PhoneFixture(phoneID: f.first, expected: (moved, "new"))]
        next.reconnect()
        try await waitFor { next.isReady }
        await next.finish()
    }

    @Test func invalidStoredPasswordOffersReentryWithoutOpeningAConnection() async throws {
        let f = PhoneSetup()
        defer { f.clean() }
        let desk = SavedBlackmagicPhone(id: UUID(), host: f.address, title: "Desk", remoteID: f.first)
        for invalid in ["", "broken\nvalue", String(repeating: "a", count: 257)] {
            let existing = try JSONEncoder().encode([StoredPhone(phone: desk, password: invalid)])
            f.defaults.set(existing, forKey: f.key)
            let camera = await f.camera()
            camera.reconnect()
            #expect(camera.showPhoneConnection && camera.phoneToEdit == desk && f.launches == 0)
            #expect(f.defaults.data(forKey: f.key) == existing)
        }
    }

    @Test func staleOrUnreadablePhoneListCannotStartAConnection() async throws {
        let f = PhoneSetup()
        defer { f.clean() }
        let camera = await f.camera()
        f.pair(camera)
        try await waitFor { camera.isReady }
        await camera.tether.shutdown()
        let invalid = Data("bad".utf8)
        f.defaults.set(invalid, forKey: f.key)
        camera.reconnect()
        #expect(f.launches == 1 && camera.phoneStorageProblem != nil)
        let fresh = await f.camera()
        #expect(fresh.savedPhones.isEmpty && fresh.phoneStorageProblem != nil)
        #expect(f.defaults.data(forKey: f.key) == invalid)
    }
}
