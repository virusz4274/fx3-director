import Foundation
import StudioCore
import Testing
@testable import FX3Director

@MainActor private final class RememberedLampLink: LEDLYDReconnectable {
    let devices: [LEDLYDDevice]
    let report: [UInt8]
    var onDisconnect: ((String) -> Void)?
    var onLinkLoss: ((String) -> Void)?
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
    func read() async throws -> [UInt8] { reads += 1; return report }
    func write(_ bytes: [UInt8]) async throws { writes += 1 }
    func disconnect() { closed = true }
}

@MainActor private final class LampFixture {
    let key = LEDLYDDevice(id: UUID(), name: "LTF_MWRGB")
    let fill = LEDLYDDevice(id: UUID(), name: "LTF_MWRGB")
    var report: [UInt8] = [1, 1, 60, 55, 0, 0, 100, 1, 0, 0]
    var links: [RememberedLampLink] = []

    func rig(_ prefs: UserDefaults) -> LEDLYDRig {
        LEDLYDRig(defaults: prefs) {
            LEDLYDController(makeTransport: {
                let link = RememberedLampLink(devices: [self.key, self.fill, self.key], report: self.report)
                self.links.append(link)
                return link
            }, reconnectDelays: [0], defaults: prefs)
        }
    }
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
