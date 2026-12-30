import Foundation
import StudioCore
import Testing
@testable import FX3Director

/// Exercise failed readback one key at a time in an isolated preferences suite.
final class RejectingLightingDefaults: UserDefaults {
    var rejectedKey: String?

    override func set(_ value: Any?, forKey key: String) {
        if rejectedKey != key { super.set(value, forKey: key) }
    }

    override func set(_ value: Int, forKey key: String) {
        if rejectedKey != key { super.set(value, forKey: key) }
    }

    override func removeObject(forKey key: String) {
        if rejectedKey != key { super.removeObject(forKey: key) }
    }
}

private final class SavedStrip: WLEDTransport {
    var mac: String
    var timeout = false, loseReadback = false
    var onRead: (() -> Void)?
    var reads = 0, writes = 0, closed = false
    init(_ mac: String) { self.mac = mac }

    func read() async throws -> Data {
        reads += 1
        onRead?()
        if timeout || (loseReadback && writes > 0) { throw URLError(.timedOut) }
        return Data("""
        {"info":{"mac":"\(mac)","ver":"0.15.0","live":false,"leds":{"count":20}},
         "state":{"on":true,"bri":100,"transition":0,"playlist":-1,"udpn":{"send":false},
         "seg":[{"id":0,"start":0,"stop":20,"on":true,"bri":99,"col":[[255,0,0]],"fx":0}]}}
        """.utf8)
    }
    func write(_ body: Data) async throws { writes += 1 }
    func close() { closed = true }
}

@MainActor @Test func lightingWLEDFailedSavesKeepLastVerifiedListAndBlockStaleReconnect() async throws {
    let suite = "SavedLights.\(UUID())"
    let prefs = try #require(RejectingLightingDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let saved = SavedWLED(id: DeviceID("wled.000000000001"), address: "192.168.1.22")
    var attempts = 0
    func studio() -> StudioLighting {
        StudioLighting(amaran: Amaran(), demo: false, defaults: prefs) { _ in
            attempts += 1
            return WLEDController(transport: SavedStrip("000000000001"))
        }
    }

    prefs.rejectedKey = SavedWLED.key
    let first = studio()
    await first.connectWLED(address: saved.address)
    #expect(first.wledStorageProblem != nil && first.savedWLED.isEmpty)
    #expect(!first.endpoints.isEmpty && prefs.object(forKey: SavedWLED.key) == nil)
    first.shutdown()

    prefs.rejectedKey = nil
    prefs.set(try JSONEncoder().encode([saved]), forKey: SavedWLED.key)
    prefs.rejectedKey = SavedWLED.key
    let moved = studio()
    await moved.connectWLED(address: "192.168.1.23")
    #expect(moved.savedWLED == [saved] && moved.wledStorageProblem != nil)
    moved.disconnect(try #require(moved.wled.first))
    await moved.reconnectWLED(saved)
    #expect(!moved.canConnectWLED && moved.endpoints.isEmpty && attempts == 2)
    moved.shutdown()

    let reopened = studio()
    reopened.removeWLED(saved)
    #expect(reopened.wledStorageProblem != nil && reopened.offlineWLED == [saved])
    #expect(try SavedWLED.load(prefs) == [saved])
    await reopened.reconnectWLED(saved)
    #expect(attempts == 2)
    reopened.shutdown()
}

@MainActor @Test func lightingWLEDRejectsChangedListsBeforeAndDuringConnection() async throws {
    let suite = "SavedLights.\(UUID())"
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let first = SavedWLED(id: DeviceID("wled.000000000001"), address: "192.168.1.22")
    let moved = SavedWLED(id: first.id, address: "192.168.1.23")
    let latest = try JSONEncoder().encode([moved])
    prefs.set(try JSONEncoder().encode([first]), forKey: SavedWLED.key)
    let link = SavedStrip("000000000001")
    let studio = StudioLighting(amaran: Amaran(), demo: false, defaults: prefs) { _ in
        WLEDController(transport: link)
    }
    defer { studio.shutdown() }
    link.onRead = { prefs.set(latest, forKey: SavedWLED.key) }
    await studio.reconnectWLED(first)
    #expect(link.closed && studio.endpoints.isEmpty && !studio.status.isEmpty)
    studio.removeWLED(first)
    await studio.reconnectWLED(first)
    #expect(link.reads == 1 && link.writes == 0 && studio.wled.isEmpty)
    #expect(prefs.data(forKey: SavedWLED.key) == latest)
}

@MainActor @Test func lightingWLEDLostWriteReadbackRequiresReconnectWithoutReplaying() async throws {
    let suite = "SavedLights.\(UUID())"
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    var links = [SavedStrip]()
    let studio = StudioLighting(amaran: Amaran(), demo: false, defaults: prefs) { _ in
        let link = SavedStrip("000000000001")
        links.append(link)
        return WLEDController(transport: link)
    }
    defer { studio.shutdown() }
    await studio.connectWLED(address: "192.168.1.22")
    let session = try #require(studio.wled.first)
    let target = try #require(session.endpoints.last)
    let link = try #require(links.first)
    link.loseReadback = true
    let receipt = try await session.apply(.init(brightness: 20), to: target, permitted: { true })
    #expect(receipt.outcome == .unknown && link.writes == 1 && link.closed)
    #expect(studio.endpoints.isEmpty && studio.wled.isEmpty && links.count == 1)
    let saved = try #require(studio.offlineWLED.first)
    await studio.reconnectWLED(saved)
    #expect(studio.endpoints.last?.id == target.id && studio.endpoints.last?.session != target.session)
    #expect(links.map(\.writes) == [1, 0])
}

@MainActor @Test func lightingWLEDReadFailureReturnsOnlyAffectedControllerToSavedList() async throws {
    let suite = "SavedLights.\(UUID())"
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let a = "192.168.1.22", b = "192.168.1.23"
    let firstID = "000000000001", secondID = "000000000002"
    var mac = firstID
    var links = [SavedStrip]()
    let studio = StudioLighting(amaran: Amaran(), demo: false, defaults: prefs) { address in
        let link = SavedStrip(address == a ? mac : secondID)
        links.append(link)
        return WLEDController(transport: link)
    }
    defer { studio.shutdown() }
    await studio.connectWLED(address: a)
    await studio.connectWLED(address: b)
    let saved = try #require(studio.savedWLED.first)
    let old = try #require(studio.wled.first)
    let other = try #require(studio.wled.last)
    let target = try #require(old.endpoints.last)
    studio.bind("key", to: target.id)
    let bindings = studio.bindings
    try #require(links.count == 2)

    links[0].timeout = true
    await #expect(throws: LightingError.self) { try await old.refresh() }
    #expect(studio.offlineWLED == [saved] && studio.endpoints == other.endpoints)
    #expect(studio.offlineName(for: target.id) != nil && studio.snapshot().isEmpty)
    #expect(links[0].closed && !links[1].closed)
    await studio.reconnectWLED(saved)
    let replacement = try #require(studio.wled.first { $0.identity == saved.id })
    let fresh = try studio.baseline.endpoint(for: "key")
    #expect(fresh.session != target.session && studio.offlineWLED.isEmpty)
    await #expect(throws: LightingError.self) {
        try await replacement.apply(.init(brightness: 20), to: target, permitted: { true })
    }

    mac = "000000000003"
    links.last?.mac = mac
    await #expect(throws: LightingError.self) { try await replacement.refresh() }
    #expect(studio.offlineWLED == [saved] && studio.endpoints == other.endpoints)
    await studio.reconnectWLED(saved)
    #expect(studio.offlineWLED == [saved] && studio.endpoints == other.endpoints)
    #expect(links.count == 4 && links.allSatisfy { $0.writes == 0 })
    studio.removeWLED(saved)
    #expect(studio.savedWLED.map(\.address) == [b] && studio.bindings == bindings)
    #expect(try SavedWLED.load(prefs) == studio.savedWLED)
}

@MainActor @Test func lightingWLEDReopensOfflineAndChecksIdentityBeforeRegistering() async throws {
    let suite = "SavedLights.\(UUID())"
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let address = "192.168.1.22", moved = "192.168.1.23"
    var mac = "invalid"
    var links = [SavedStrip]()
    func studio(demo: Bool = false) -> StudioLighting {
        StudioLighting(amaran: Amaran(), demo: demo, defaults: prefs) { _ in
            let link = SavedStrip(mac)
            links.append(link)
            return WLEDController(transport: link)
        }
    }

    let first = studio()
    await first.connectWLED(address: address)
    #expect(first.savedWLED.isEmpty && links.first?.closed == true)
    mac = "000000000001"
    await first.connectWLED(address: address)
    let item = try #require(first.savedWLED.first)
    let segment = try #require(first.endpoints.last)
    first.bind("fill", to: segment.id)
    first.allowAI(true, for: "fill")
    let bindings = first.bindings
    #expect(first.offlineWLED.isEmpty && item.address == address)
    first.shutdown()

    let demo = studio(demo: true)
    await demo.connectWLED(address: address)
    #expect(demo.savedWLED.isEmpty)
    let fresh = studio()
    #expect(fresh.offlineWLED == [item] && links.count == 2)
    #expect(fresh.offlineName(for: segment.id) == "\(item.label) · Segment 0")
    #expect(fresh.endpoints.isEmpty && fresh.snapshot().isEmpty && fresh.bindings == bindings)
    mac = "000000000002"
    await fresh.reconnectWLED(item)
    await fresh.connectWLED(address: address)
    #expect(links.count == 4 && links.allSatisfy { $0.closed })
    #expect(fresh.wled.isEmpty && fresh.savedWLED == [item] && fresh.bindings == bindings)
    mac = "000000000001"
    await fresh.reconnectWLED(item)
    let controller = try #require(fresh.wled.first)
    let current = try fresh.baseline.endpoint(for: "fill")
    #expect(current.id == segment.id && current.session != segment.session)
    fresh.removeWLED(item)
    #expect(fresh.savedWLED == [item])
    fresh.disconnect(controller)
    #expect(fresh.offlineWLED == [item] && fresh.endpoints.isEmpty)
    await fresh.connectWLED(address: moved)
    let updated = try #require(fresh.savedWLED.first)
    #expect(fresh.savedWLED.count == 1 && updated.id == item.id && updated.address == moved)
    fresh.shutdown()

    let last = studio()
    #expect(last.offlineWLED == [updated])
    last.removeWLED(updated)
    await last.reconnectWLED(updated)
    #expect(links.count == 6 && links.allSatisfy { $0.reads == 1 && $0.writes == 0 && $0.closed })
    #expect(studio().savedWLED.isEmpty && last.bindings == bindings)
}

@MainActor @Test func lightingWLEDPreservesInvalidSavedControllers() async throws {
    let suite = "SavedLights.\(UUID())"
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let invalid = SavedWLED(id: DeviceID("wled.000000000001"), address: "example.com")
    let data = try JSONEncoder().encode([invalid])
    prefs.set(data, forKey: SavedWLED.key)
    let studio = StudioLighting(amaran: Amaran(), demo: false, defaults: prefs) { _ in
        WLEDController(transport: SavedStrip("000000000002"))
    }
    #expect(studio.wledStorageProblem != nil && studio.savedWLED.isEmpty)
    await studio.connectWLED(address: "192.168.1.22")
    #expect(!studio.endpoints.isEmpty && studio.savedWLED.isEmpty)
    #expect(prefs.data(forKey: SavedWLED.key) == data)
    studio.shutdown()
}

@MainActor @Test func lightingOfflineLEDLYDRoleUsesExactDeviceWithoutLiveEndpoint() throws {
    let suite = "SavedLights.\(UUID())"
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let device = LEDLYDDevice(id: UUID(), name: "LTF_MWRGB")
    let id = EndpointID(device: DeviceID("ledlyd.\(device.id.uuidString)"))
    prefs.set(try JSONEncoder().encode([device]), forKey: "LEDLYD.devices.v1")
    prefs.set([device.id.uuidString: "Softbox"], forKey: "LEDLYD.lightNames")
    prefs.set(try JSONEncoder().encode(["key": LightBinding(endpoint: id)]), forKey: EquipmentProfiles.legacyKey)
    let studio = StudioLighting(amaran: Amaran(), demo: false, defaults: prefs)
    let lamp = try #require(studio.ledlyd.lamps.first)
    #expect(studio.savedLampID(lamp) == id && studio.role(for: id) == "key")
    #expect(studio.offlineName(for: id)?.hasPrefix("Softbox · ") == true)
    #expect(studio.offlineName(for: EndpointID(device: id.device, channel: "other")) == nil)
    #expect(studio.endpoints.isEmpty && studio.snapshot().isEmpty)
    studio.shutdown()
}
