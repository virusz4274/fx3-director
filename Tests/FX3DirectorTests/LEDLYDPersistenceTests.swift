import Foundation
import StudioCore
import Testing
@testable import FX3Director

@MainActor private final class RememberedLampLink: LEDLYDReconnectable {
    let devices: [LEDLYDDevice]
    var report: [UInt8]
    var clampAt: UInt8?
    var onDisconnect: ((String) -> Void)?
    var onLinkLoss: ((String) -> Void)?
    var onRead: (() -> Void)?
    var beforeWritable: (@MainActor () -> Void)?
    var scans = 0, reads = 0, writes = 0
    var connections: [UUID] = [], reconnections: [UUID] = []
    var closed = false

    init(devices: [LEDLYDDevice], report: [UInt8]) {
        self.devices = devices
        self.report = report
    }

    func scan() async throws -> [LEDLYDDevice] { scans += 1; return devices }
    func connect(_ device: LEDLYDDevice) async throws { connections.append(device.id) }
    func reconnect(_ device: LEDLYDDevice) async throws { reconnections.append(device.id) }
    func read() async throws -> [UInt8] { reads += 1; onRead?(); return report }
    func waitUntilWritable() async throws {
        guard let beforeWritable else { return }
        await Task.yield()
        beforeWritable()
    }
    func write(_ bytes: [UInt8]) async throws {
        writes += 1
        report = bytes
        if let clampAt { report[3] = max(report[3], clampAt) }
    }
    func disconnect() { closed = true }
}

@MainActor private final class LampFixture {
    let key = LEDLYDDevice(id: UUID(), name: "LTF_MWRGB")
    let fill = LEDLYDDevice(id: UUID(), name: "LTF_MWRGB")
    var report: [UInt8] = [1, 1, 60, 55, 0, 0, 100, 1, 0, 0]
    var links: [RememberedLampLink] = []
    var onRead: (() -> Void)?

    func rig(_ prefs: UserDefaults) -> LEDLYDRig {
        LEDLYDRig(defaults: prefs) {
            LEDLYDController(makeTransport: {
                let link = RememberedLampLink(devices: [self.key, self.fill, self.key], report: self.report)
                link.onRead = self.onRead
                self.links.append(link)
                return link
            }, settleDelay: 0, retryDelays: [0], reconnectDelays: [0], defaults: prefs)
        }
    }
}

@MainActor @Test func lightingLEDLYDRechecksPendingAIWriteAfterBluetoothWait() async throws {
    enum Event: CaseIterable { case none, revoke, lock, externalEdit }
    for event in Event.allCases {
        let key = LEDLYDDevice(id: UUID(), name: "White lamp")
        let link = RememberedLampLink(devices: [key], report: [1, 1, 60, 55, 0, 0, 100, 1, 0, 0])
        let rig = LEDLYDRig { LEDLYDController(makeTransport: { link }, settleDelay: 0, retryDelays: []) }
        let lights = StudioLighting(amaran: Amaran(), demo: true)
        lights.register(rig)
        defer { lights.shutdown() }
        await rig.scan()
        await rig.add(key)
        let target = try #require(rig.endpoints.first)
        lights.bind("key", to: target.id)
        lights.allowAI(true, for: "key")
        let plan = try lights.plan([.init(role: "key", change: .init(brightness: 30))], automated: true)
        link.beforeWritable = { [weak lights, weak link] in
            switch event {
            case .none: break
            case .revoke: lights?.allowAI(false, for: "key")
            case .lock: lights?.isLocked = { true }
            case .externalEdit: link?.report[2] = 40
            }
        }
        let report = await lights.apply(plan)
        #expect(link.writes == (event == .none ? 1 : 0))
        #expect(rig.endpoints.first?.reading.brightness == (event == .none ? 30 : event == .externalEdit ? 40 : 60))
        #expect((report.results.first?.receipt.outcome == .confirmed) == (event == .none))
    }
}

@MainActor @Test func lightingLEDLYDStaleReconnectAndAutomaticRecoveryDoNotOpenBluetooth() async throws {
    let suite = "LEDLYDTests.\(UUID())"
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let fixture = LampFixture(), live = fixture.rig(prefs)
    await live.scan()
    await live.add(fixture.key)
    let active = try #require(live.selected)
    let other = fixture.rig(prefs), stale = fixture.rig(prefs)
    let row = try #require(stale.selected)
    other.remove(try #require(other.selected))
    stale.reconnect(row)
    #expect(row.phase == .idle && stale.storageProblem != nil)
    fixture.links.first?.onLinkLoss?("Interrupted")
    let deadline = ContinuousClock.now + .seconds(1)
    while active.phase == .reconnecting && ContinuousClock.now < deadline { await Task.yield() }
    #expect(live.storageProblem != nil && live.endpoints.isEmpty && active.phase == .idle)
    #expect(fixture.links.count == 1 && fixture.links.first?.closed == true)
    #expect(fixture.rig(prefs).lamps.isEmpty)
}

@MainActor @Test func lightingLEDLYDRemovalDuringReconnectOrRediscoveryRejectsLateReading() async throws {
    for rediscover in [false, true] {
        let suite = "LEDLYDTests.\(UUID())"
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let fixture = LampFixture(), first = fixture.rig(prefs)
        await first.scan()
        await first.add(fixture.key)
        first.disconnectAll()
        let other = fixture.rig(prefs), saved = try #require(other.selected)
        let stale = fixture.rig(prefs), row = try #require(stale.selected)
        if rediscover {
            fixture.report = []
            stale.reconnect(row)
            let deadline = ContinuousClock.now + .seconds(1)
            while row.phase == .reconnecting && ContinuousClock.now < deadline { await Task.yield() }
            try #require(row.error != nil)
            fixture.report = [1, 1, 37, 55, 0, 0, 100, 1, 0, 0]
        }
        fixture.onRead = { [weak other] in other?.remove(saved) }
        if rediscover {
            await stale.scan()
            await stale.add(fixture.key)
        } else {
            stale.reconnect(row)
            let deadline = ContinuousClock.now + .seconds(1)
            while row.phase == .reconnecting && ContinuousClock.now < deadline { await Task.yield() }
        }
        #expect(other.lamps.isEmpty && stale.storageProblem != nil && stale.endpoints.isEmpty)
        #expect(stale.selected?.phase == .idle && stale.selected?.reading == nil)
        #expect(fixture.links.last?.reads == 1 && fixture.links.allSatisfy { $0.closed && $0.writes == 0 })
        #expect(fixture.rig(prefs).lamps.isEmpty)
    }
}

@MainActor @Test func lightingLEDLYDUnreadableListRemainsUntouchedDuringNewConnection() async throws {
    let suite = "LEDLYDTests.\(UUID())"
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let fixture = LampFixture()
    let invalid = try JSONEncoder().encode([fixture.key, fixture.key])
    prefs.set(invalid, forKey: "LEDLYD.devices.v1")
    let rig = fixture.rig(prefs)
    #expect(rig.storageProblem != nil && rig.lamps.isEmpty && fixture.links.isEmpty)
    await rig.scan()
    await rig.add(fixture.fill)
    #expect(rig.endpoints.count == 1 && fixture.links.first?.writes == 0)
    rig.disconnectAll()
    #expect(rig.lamps.isEmpty && prefs.data(forKey: "LEDLYD.devices.v1") == invalid)
}

@MainActor @Test func lightingLEDLYDUnverifiedFirstSaveRemainsTemporary() async throws {
    let suite = "LEDLYDTests.\(UUID())"
    let prefs = try #require(RejectingLightingDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    prefs.rejectedKey = "LEDLYD.devices.v1"
    let fixture = LampFixture(), rig = fixture.rig(prefs)
    await rig.scan()
    await rig.add(fixture.key)
    let lamp = try #require(rig.selected)
    #expect(lamp.reading != nil && !rig.isSaved(lamp) && rig.storageProblem != nil)
    rig.disconnectAll()
    #expect(rig.lamps.isEmpty && fixture.rig(prefs).lamps.isEmpty)
    #expect(fixture.links.count == 1 && fixture.links.first?.writes == 0)
}

@MainActor @Test func lightingLEDLYDFailedMinimumSaveAndResetWarnWithoutWritingToLamp() async throws {
    let suite = "LEDLYDTests.\(UUID())"
    let prefs = try #require(RejectingLightingDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let fixture = LampFixture(), rig = fixture.rig(prefs)
    let key = "LEDLYD.minimumKelvin.\(fixture.key.id.uuidString)"
    fixture.report[3] = 27
    await rig.scan()
    await rig.add(fixture.key)
    let lamp = try #require(rig.selected)
    prefs.rejectedKey = key
    lamp.useReportedMinimum()
    #expect(lamp.minimumProblem != nil && !lamp.minimumIsSaved)
    #expect(lamp.kelvinRange.lowerBound == 2500 && prefs.object(forKey: key) == nil)

    rig.disconnectAll()
    prefs.rejectedKey = nil
    prefs.set(2700, forKey: key)
    prefs.rejectedKey = key
    rig.reconnect(lamp)
    let deadline = ContinuousClock.now + .seconds(1)
    while lamp.phase == .reconnecting && ContinuousClock.now < deadline { await Task.yield() }
    try #require(lamp.minimumIsSaved)
    lamp.resetTemperatureRange()
    #expect(lamp.minimumProblem != nil && !lamp.minimumIsSaved)
    #expect(lamp.kelvinRange.lowerBound == 2500 && prefs.integer(forKey: key) == 2700)
    #expect(fixture.links.allSatisfy { $0.writes == 0 })
    rig.disconnectAll()
}

@MainActor @Test func lightingLEDLYDMalformedMinimumIsPreservedAtStartupAndWhileConnected() async throws {
    let suite = "LEDLYDTests.\(UUID())"
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let fixture = LampFixture(), rig = fixture.rig(prefs)
    let key = "LEDLYD.minimumKelvin.\(fixture.key.id.uuidString)"
    fixture.report[3] = 27
    prefs.set("2600", forKey: key)
    await rig.scan()
    await rig.add(fixture.key)
    let lamp = try #require(rig.selected)
    #expect(lamp.minimumProblem != nil && !lamp.minimumIsSaved && lamp.kelvinRange.lowerBound == 2500)
    lamp.useReportedMinimum()
    #expect(prefs.object(forKey: key) as? String == "2600")
    rig.disconnectAll()
    prefs.removeObject(forKey: key)
    rig.reconnect(lamp)
    let deadline = ContinuousClock.now + .seconds(1)
    while lamp.phase == .reconnecting && ContinuousClock.now < deadline { await Task.yield() }
    try #require(lamp.suggestedMinimum == 2700 && lamp.minimumProblem == nil)
    prefs.set(2900, forKey: key)
    lamp.useReportedMinimum()
    #expect(lamp.minimumProblem != nil && !lamp.minimumIsSaved && prefs.integer(forKey: key) == 2900)
    #expect(fixture.links.allSatisfy { $0.writes == 0 })
    rig.disconnectAll()
}

@MainActor @Test func lightingLEDLYDStaleRangeChangesPreserveNewerMinimum() async throws {
    let suite = "LEDLYDTests.\(UUID())"
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let fixture = LampFixture(), rig = fixture.rig(prefs)
    let key = "LEDLYD.minimumKelvin.\(fixture.key.id.uuidString)"
    fixture.report[3] = 27
    await rig.scan()
    await rig.add(fixture.key)
    let lamp = try #require(rig.selected)
    // Another copy saved 2600 K after this connection opened.
    prefs.set(2600, forKey: key)
    lamp.useReportedMinimum()
    #expect(lamp.minimumProblem != nil && !lamp.minimumIsSaved && prefs.integer(forKey: key) == 2600)
    for refresh in [false, true] {
        rig.disconnectAll()
        prefs.set(2700, forKey: key)
        rig.reconnect(lamp)
        let deadline = ContinuousClock.now + .seconds(1)
        while lamp.phase == .reconnecting && ContinuousClock.now < deadline { await Task.yield() }
        try #require(lamp.phase == .ready && lamp.minimumIsSaved && lamp.minimumProblem == nil)
        prefs.set(2600, forKey: key)
        if refresh {
            fixture.links.last?.report[3] = 25
            await lamp.refresh()
        } else {
            lamp.resetTemperatureRange()
        }
        #expect(lamp.minimumProblem != nil && lamp.kelvinRange.lowerBound == 2500 && !lamp.minimumIsSaved)
        #expect(prefs.integer(forKey: key) == 2600)
    }
    #expect(fixture.links.allSatisfy { $0.writes == 0 })
    rig.disconnectAll()
}

@MainActor @Test func lightingLEDLYDTemporaryMinimumNeedsExplicitSaveAndPreservesEarlierChoice() async throws {
    let suite = "LEDLYDTests.\(UUID())"
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let fixture = LampFixture(), first = fixture.rig(prefs)
    await first.scan()
    await first.add(fixture.key)
    let lamp = try #require(first.selected)
    let original = try #require(fixture.links.last)
    original.clampAt = 27
    await lamp.adjust(.init(brightness: 60, kelvin: 2500))?.value
    #expect(lamp.kelvinRange.lowerBound == 2700 && lamp.suggestedMinimum == 2700 && !lamp.minimumIsSaved)
    first.disconnectAll()

    @MainActor func reopen() async throws -> LEDLYDController {
        let rig = fixture.rig(prefs)
        let restored = try #require(rig.selected)
        rig.reconnect(restored)
        let deadline = ContinuousClock.now + .seconds(1)
        while restored.phase == .reconnecting && ContinuousClock.now < deadline { await Task.yield() }
        try #require(restored.phase == .ready)
        return restored
    }

    let temporary = try await reopen()
    #expect(temporary.kelvinRange.lowerBound == 2500)
    let secondLink = try #require(fixture.links.last)
    secondLink.clampAt = 26
    await temporary.adjust(.init(brightness: 60, kelvin: 2500))?.value
    temporary.useReportedMinimum()
    #expect(temporary.minimumIsSaved && temporary.suggestedMinimum == nil && secondLink.writes == 1)
    temporary.disconnect()

    let saved = try await reopen()
    #expect(saved.kelvinRange.lowerBound == 2600 && saved.minimumIsSaved)
    let thirdLink = try #require(fixture.links.last)
    thirdLink.clampAt = 27
    await saved.adjust(.init(brightness: 60, kelvin: 2600))?.value
    #expect(saved.kelvinRange.lowerBound == 2700 && !saved.minimumIsSaved && saved.suggestedMinimum == 2700)
    thirdLink.report[3] = 26
    await saved.refresh()
    #expect(saved.kelvinRange.lowerBound == 2600 && saved.minimumIsSaved)
    saved.disconnect()

    let final = try await reopen()
    #expect(final.kelvinRange.lowerBound == 2600 && final.minimumIsSaved)
    final.resetTemperatureRange()
    final.disconnect()
    let reset = try await reopen()
    #expect(reset.kelvinRange.lowerBound == 2500 && !reset.minimumIsSaved)
    #expect(fixture.links.map(\.writes) == [1, 1, 1, 0, 0])
    reset.disconnect()
}

@MainActor @Test func lightingLEDLYDRestartWaitsForExplicitReconnectAndFreshReading() async throws {
    let suite = "LEDLYDTests.\(UUID())"
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let fixture = LampFixture(), first = fixture.rig(prefs)
    await first.scan()
    await first.add(fixture.key)
    let original = try #require(first.endpoints.first)
    #expect(fixture.rig(prefs).lamps.first?.device == fixture.key)
    first.disconnectAll()
    #expect(first.lamps.compactMap { $0.device } == [fixture.key])
    #expect(first.lamps.first?.phase == .idle && first.lamps.first?.reading == nil)
    #expect(first.endpoints.isEmpty && fixture.links.first?.closed == true)

    fixture.report = [1, 1, 41, 38, 0, 0, 100, 1, 0, 0]
    let restored = fixture.rig(try #require(UserDefaults(suiteName: suite)))
    let lamp = try #require(restored.lamps.first)
    #expect(lamp.device == fixture.key && lamp.phase == .idle && lamp.reading == nil)
    #expect(restored.endpoints.isEmpty && fixture.links.count == 1)
    restored.reconnect(lamp)
    let deadline = ContinuousClock.now + .seconds(1)
    while lamp.phase == .reconnecting && ContinuousClock.now < deadline { await Task.yield() }
    let link = try #require(fixture.links.last)
    #expect(fixture.links.count == 2 && link.scans == 0 && link.connections.isEmpty)
    #expect(link.reconnections == [fixture.key.id] && link.reads == 1)
    #expect(fixture.links.allSatisfy { $0.writes == 0 })
    #expect(lamp.phase == .ready && lamp.reading?.setting == LEDLYDSetting(brightness: 41, kelvin: 3800))
    let fresh = try #require(restored.endpoints.first)
    #expect(fresh.id == original.id && fresh.session != original.session)
    restored.disconnect(lamp)
    #expect(link.closed && lamp.phase == .idle && lamp.reading == nil)
    #expect(restored.endpoints.isEmpty && restored.lamps.count == 1)
    #expect(fixture.rig(prefs).lamps.compactMap { $0.device } == [fixture.key])
}

@MainActor @Test func lightingLEDLYDStaleAdditionAndRemovalPreserveNewerList() async throws {
    let suite = "LEDLYDTests.\(UUID())"
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let fixture = LampFixture(), first = fixture.rig(prefs), stale = fixture.rig(prefs)
    await first.scan()
    await first.add(fixture.key)
    await stale.scan()
    await stale.add(fixture.fill)
    #expect(stale.storageProblem != nil && stale.endpoints.count == 1)
    stale.disconnectAll()
    let other = fixture.rig(prefs)
    #expect(other.lamps.compactMap(\.device) == [fixture.key])
    let saved = try #require(other.selected)
    await first.scan()
    await first.add(fixture.fill)
    other.remove(saved)
    #expect(other.storageProblem != nil && other.selected === saved)
    #expect(fixture.rig(prefs).lamps.compactMap(\.device) == [fixture.key, fixture.fill])
    first.disconnectAll()
}

@MainActor @Test func lightingLEDLYDFailedRenamesPresetChangesAndRemovalKeepVerifiedValues() throws {
    let suite = "LEDLYDTests.\(UUID())"
    let prefs = try #require(RejectingLightingDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let fixture = LampFixture(), library = LEDLYDPresets(defaults: prefs)
    library.nickname(for: fixture.key).wrappedValue = "Softbox"
    library.name = "Morning"
    let report = try LEDLYDReport(fixture.report)
    library.save(report)

    prefs.rejectedKey = "LEDLYD.lightNames"
    library.nickname(for: fixture.key).wrappedValue = "Window"
    #expect(library.namesProblem != nil && library.name(for: fixture.key) == "Softbox")
    prefs.rejectedKey = "LEDLYD.presets"
    fixture.report[2] = 10
    library.save(try LEDLYDReport(fixture.report))
    #expect(library.presetsProblem != nil && library.values["Morning"] == report.setting)
    let reopened = LEDLYDPresets(defaults: prefs)
    reopened.remove("Morning")
    #expect(reopened.presetsProblem != nil && reopened.values == library.values)
    let final = LEDLYDPresets(defaults: prefs)
    #expect(final.name(for: fixture.key) == "Softbox" && final.values == library.values)
}

@MainActor @Test func lightingLEDLYDConflictingNamesAndPresetsProtectNewerChoices() throws {
    let suite = "LEDLYDTests.\(UUID())"
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let fixture = LampFixture()
    let first = LEDLYDPresets(defaults: prefs), other = LEDLYDPresets(defaults: prefs)
    first.nickname(for: fixture.key).wrappedValue = "Softbox"
    other.nickname(for: fixture.fill).wrappedValue = "Desk"
    first.nickname(for: fixture.key).wrappedValue = "Window"
    other.nickname(for: fixture.key).wrappedValue = "Stale"
    #expect(first.namesProblem == nil && other.namesProblem != nil)
    let report = try LEDLYDReport(fixture.report)
    first.name = "Morning"
    first.save(report)
    let stale = LEDLYDPresets(defaults: prefs)
    first.name = "Night"
    first.save(report)
    stale.remove("Morning")
    let reopened = LEDLYDPresets(defaults: prefs)
    #expect(stale.presetsProblem != nil && reopened.values == first.values)
    #expect(reopened.name(for: fixture.key) == "Window" && reopened.name(for: fixture.fill) == "Desk")
}

@MainActor @Test func lightingLEDLYDOnlyRemembersConfirmedLamps() async throws {
    let suite = "LEDLYDTests.\(UUID())"
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let fixture = LampFixture(), rig = fixture.rig(prefs)
    fixture.report = []
    await rig.scan()
    #expect(rig.available == [fixture.key, fixture.fill])
    #expect(fixture.rig(prefs).lamps.isEmpty)
    await rig.add(fixture.key)
    #expect(fixture.links.first?.reads == 1 && rig.endpoints.isEmpty)
    rig.disconnectAll()
    #expect(fixture.rig(prefs).lamps.isEmpty)
}

@MainActor @Test func lightingLEDLYDSameNameLampsCanBeForgottenIndependently() async throws {
    let suite = "LEDLYDTests.\(UUID())"
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let fixture = LampFixture(), rig = fixture.rig(prefs)
    await rig.scan()
    await rig.add(fixture.key)
    await rig.scan()
    #expect(rig.available == [fixture.fill])
    await rig.add(fixture.fill)
    #expect(rig.endpoints.count == 2)
    rig.disconnectAll()

    let restored = fixture.rig(prefs)
    #expect(restored.lamps.count == 2 && restored.endpoints.isEmpty)
    let key = try #require(restored.lamps.first { $0.device == fixture.key })
    let fill = try #require(restored.lamps.first { $0.device == fixture.fill })
    restored.remove(key)
    #expect(restored.lamps.count == 1 && restored.lamps.first === fill)
    let restarted = fixture.rig(prefs)
    #expect(restarted.lamps.compactMap { $0.device } == [fixture.fill])
    await restarted.scan()
    #expect(restarted.available == [fixture.key])
    restarted.cancelScan()
    #expect(fixture.links.allSatisfy { $0.writes == 0 })
}

@MainActor @Test func lightingLEDLYDFailedReconnectCanRediscoverWithoutDuplicating() async throws {
    let suite = "LEDLYDTests.\(UUID())"
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let fixture = LampFixture(), rig = fixture.rig(prefs)
    await rig.scan()
    await rig.add(fixture.key)
    rig.disconnectAll()
    let lamp = try #require(rig.selected)
    fixture.report = []
    rig.reconnect(lamp)
    rig.reconnect(lamp)
    let deadline = ContinuousClock.now + .seconds(1)
    while lamp.phase == .reconnecting && ContinuousClock.now < deadline { await Task.yield() }
    #expect(lamp.phase == .idle && lamp.error != nil && fixture.links.count == 2)
    #expect(rig.endpoints.isEmpty && fixture.rig(prefs).lamps.first?.device == fixture.key)
    fixture.report = [1, 1, 48, 51, 0, 0, 100, 1, 0, 0]
    await rig.scan()
    #expect(rig.available == [fixture.key, fixture.fill])
    await rig.add(fixture.key)
    #expect(rig.lamps.count == 1 && rig.selected?.reading?.brightness == 48)
    #expect(fixture.rig(prefs).lamps.compactMap { $0.device } == [fixture.key])
    #expect(fixture.links.allSatisfy { $0.writes == 0 })
}

@MainActor @Test func lightingLEDLYDStudioRestoresNamesAndKeepsDemoSeparate() async throws {
    let suite = "LEDLYDTests.\(UUID())"
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let fixture = LampFixture(), rig = fixture.rig(prefs)
    await rig.scan()
    await rig.add(fixture.key)
    let library = try #require(rig.library)
    library.nickname(for: fixture.key).wrappedValue = "Softbox"
    rig.disconnectAll()

    let studio = StudioLighting(amaran: Amaran(), demo: false, defaults: prefs)
    defer { studio.shutdown() }
    let lamp = try #require(studio.ledlyd.lamps.first)
    #expect(studio.lampName(lamp).hasPrefix("Softbox · "))
    #expect(studio.endpoints.isEmpty && studio.snapshot().isEmpty)
    let demo = StudioLighting(amaran: Amaran(), demo: true, defaults: prefs)
    #expect(demo.ledlyd.lamps.isEmpty)
    await demo.prepareDemoLights()
    demo.shutdown()
    #expect(fixture.rig(prefs).lamps.compactMap { $0.device } == [fixture.key])
}
