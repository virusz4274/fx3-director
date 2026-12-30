import Foundation
import StudioCore
import Testing
@testable import FX3Director

@MainActor private final class ReconnectLamp: LEDLYDReconnectable {
    var onDisconnect: ((String) -> Void)?
    var onLinkLoss: ((String) -> Void)?
    var name = ""
    let event: (String) -> Void
    let offline: String?

    init(offline: String? = nil, event: @escaping (String) -> Void) {
        self.offline = offline
        self.event = event
    }

    func scan() async throws -> [LEDLYDDevice] { Issue.record("Unexpected scan"); return [] }
    func connect(_ device: LEDLYDDevice) async throws { Issue.record("Expected a saved connection") }
    func reconnect(_ device: LEDLYDDevice) async throws {
        name = device.name
        event("open \(name)")
    }
    func read() async throws -> [UInt8] {
        await Task.yield()
        event("read \(name)")
        if name == offline { throw LEDLYDError("Light off") }
        return [1, 1, 45, 55, 0, 0, 100, 1, 0, 0]
    }
    func write(_ bytes: [UInt8]) async throws { Issue.record("Unexpected lamp write") }
    func disconnect() {}
}

private final class ReconnectStrip: WLEDTransport {
    let mac: String
    init(_ mac: String) { self.mac = mac }
    func read() async throws -> Data {
        Data("""
        {"info":{"mac":"\(mac)","ver":"0.15.0","live":false,"leds":{"count":20}},
         "state":{"on":true,"bri":100,"transition":0,"playlist":-1,"udpn":{"send":false},
         "seg":[{"id":0,"start":0,"stop":20,"on":true,"bri":99,"col":[[255,0,0]],"fx":0}]}}
        """.utf8)
    }
    func write(_ body: Data) async throws { Issue.record("Unexpected WLED write") }
    func close() {}
}

@MainActor @Test func savedLightsReconnectSequentiallyAndRetryOnlyFailures() async throws {
    let suite = "Reconnect.\(UUID())"
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let lamps = ["Key", "Fill"].map { LEDLYDDevice(id: UUID(), name: $0) }
    let a = SavedWLED(id: DeviceID("wled.000000000001"), address: "192.168.1.21")
    let b = SavedWLED(id: DeviceID("wled.000000000002"), address: "192.168.1.22")
    prefs.set(try JSONEncoder().encode(lamps), forKey: "LEDLYD.devices.v1")
    prefs.set(try JSONEncoder().encode([a, b]), forKey: SavedWLED.key)
    var events: [String] = []
    var retry = false
    func studio(demo: Bool) -> StudioLighting {
        StudioLighting(amaran: Amaran(), makeLEDLYD: {
            ReconnectLamp(offline: retry ? nil : "Key") { events.append($0) }
        }, demo: demo, defaults: prefs) { address in
            events.append(address)
            let first = retry ? "000000000001" : "000000000099"
            return WLEDController(transport: ReconnectStrip(address == a.address ? first : "000000000002"))
        }
    }
    let demo = studio(demo: true), lights = studio(demo: false)
    defer { demo.shutdown(); lights.shutdown() }
    await demo.reconnectSavedLights()
    lights.isLocked = { true }
    await lights.reconnectSavedLights()
    #expect(events.isEmpty && lights.offlineSavedLightCount == 4)
    lights.isLocked = { false }
    await lights.reconnectSavedLights()
    #expect(events == ["open Key", "read Key", "open Fill", "read Fill", a.address, b.address])
    #expect(lights.status.contains("2 of 4") && lights.status.contains("different WLED"))
    #expect(lights.offlineWLED == [a] && lights.offlineSavedLightCount == 2)
    #expect(lights.ledlyd.lamps.first?.error == "Light off")
    retry = true
    events = []
    await lights.reconnectSavedLights()
    #expect(events == ["open Key", "read Key", a.address])
    #expect(lights.offlineSavedLightCount == 0 && !lights.reconnectingSavedLights)
    #expect(lights.status == "Reconnected 2 lights.")
}

@MainActor @Test func savedLightsStopWhenProfileChangesDuringBluetoothRead() async throws {
    let suite = "Reconnect.\(UUID())"
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let lamps = ["Key", "Fill"].map { LEDLYDDevice(id: UUID(), name: $0) }
    prefs.set(try JSONEncoder().encode(lamps), forKey: "LEDLYD.devices.v1")
    let changed = try JSONEncoder().encode(EquipmentProfiles())
    var events: [String] = []
    let lights = StudioLighting(amaran: Amaran(), makeLEDLYD: {
        ReconnectLamp { event in
            events.append(event)
            if event == "read Key" { prefs.set(changed, forKey: EquipmentProfiles.key) }
        }
    }, demo: false, defaults: prefs)
    defer { lights.shutdown() }
    await lights.reconnectSavedLights()
    await lights.reconnectSavedLights()
    #expect(events == ["open Key", "read Key"])
    #expect(lights.profileFreshnessProblem != nil && lights.status.contains("stopped"))
    #expect(!lights.reconnectingSavedLights && !lights.canReconnectSavedLights)
}
