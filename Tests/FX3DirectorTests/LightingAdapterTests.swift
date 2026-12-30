import Foundation
import StudioCore
import Testing
@testable import FX3Director

private final class StripFixture: WLEDTransport {
    var responses: [Data]
    var writes: [Data] = []
    var readCount = 0
    var loseReply = false
    var closed = false

    init(_ responses: [Data]) { self.responses = responses }

    func read() async throws -> Data {
        readCount += 1
        guard !responses.isEmpty else { throw URLError(.timedOut) }
        return responses.removeFirst()
    }
    func write(_ body: Data) async throws {
        writes.append(body)
        if loseReply { throw URLError(.timedOut) }
    }
    func close() { closed = true }
}

private func strip(level: Int = 51, master: Int = 220, start: Int = 60, fx: Int = 0, live: Bool = false,
                   playlist: Int = -1, sync: Bool = false, capability: Int = 1, mac: String = "000000000001",
                   colour: String = "255,0,0", firstLevel: Int = 22) -> Data {
    Data("""
    {"info":{"mac":"\(mac)","ver":"0.15.0","live":\(live),"leds":{"count":100,"seglc":[1,1,\(capability)]}},
     "state":{"on":true,"bri":\(master),"transition":0,"playlist":\(playlist),"udpn":{"send":\(sync)},"seg":[
        {"id":0,"start":0,"stop":25,"on":true,"bri":\(firstLevel),"col":[[10,15,20]],"fx":0},
        {"id":1,"start":25,"stop":60,"on":true,"bri":120,"col":[[16,25,24]],"fx":5},
        {"id":2,"start":\(start),"stop":100,"on":true,"bri":\(level),"col":[[\(colour)],[0,0,0]],"fx":\(fx)}
     ]}}
    """.utf8)
}

@MainActor @Test func lightingMixedBLEAndWLEDSegment() async throws {
    let studio = StudioLighting(amaran: Amaran(), demo: true, defaults: nil)
    let link = StripFixture([strip(), strip(), strip(level: 102)])
    let controller = WLEDController(transport: link)
    try await controller.refresh()
    studio.register(controller)
    await studio.ledlyd.scan()
    let softbox = try #require(studio.ledlyd.available.first)
    await studio.ledlyd.add(softbox)
    let key = try #require(studio.ledlyd.endpoints.first)
    let background = try #require(controller.endpoints.last)
    studio.bind("key", to: key.id)
    studio.bind("background", to: background.id)
    let requests = [SceneLight(role: "key", change: .init(brightness: 35, colour: .white(4500))),
                    .init(role: "fill", change: .init(brightness: 15), required: false),
                    .init(role: "background", change: .init(brightness: 40))]
    let plan = try studio.plan(requests)
    #expect(link.writes.isEmpty)
    let report = await studio.apply(plan)
    try report.requireSuccess()
    #expect(report.results.map(\.receipt.outcome) == [.confirmed, .confirmed, .skipped])
    #expect(studio.ledlyd.endpoints.first?.reading == requests[0].change)
    #expect(controller.endpoints.last?.reading.brightness == 40)
    #expect(link.writes.count == 1)
    let packet = try #require(link.writes.first)
    #expect(String(decoding: packet, as: UTF8.self) == #"{"seg":[{"bri":102,"id":2}],"udpn":{"nn":true},"v":true}"#)
    #expect(studio.snapshot().count == 2)
    studio.shutdown()
    #expect(studio.endpoints.isEmpty && link.closed)
}

@MainActor @Test func lightingWLEDUnsafeAndUnsupported() async throws {
    for address in ["localhost", "127.0.0.1", "10.1.1.3:80", "8.8.8.8", "10.0.2.3/other", "10.0.2.003"] {
        #expect(throws: LightingError.self) { try WLEDController(address: address) }
    }
    for document in [strip(live: true), strip(sync: true), strip(playlist: 3), strip(fx: 2),
                     strip(start: 55), strip(capability: 3)] {
        let link = StripFixture([document, document])
        let controller = WLEDController(transport: link)
        try await controller.refresh()
        let target = try #require(controller.endpoints.last)
        await #expect(throws: LightingError.self) {
            try await controller.apply(.init(colour: .rgb(0, 0, 255)), to: target, permitted: { true })
        }
        #expect(link.writes.isEmpty)
    }
    let broken = WLEDController(transport: StripFixture([Data("{}".utf8)]))
    await #expect(throws: LightingError.self) { try await broken.refresh() }
    #expect(broken.endpoints.isEmpty)
}

@MainActor @Test func lightingWLEDRechecksIdentityLayoutAndExternalChanges() async throws {
    for changed in [strip(start: 65), strip(level: 60), strip(master: 200), strip(fx: 12),
                    strip(mac: "000000000002"), strip(sync: true), strip(firstLevel: 70)] {
        let link = StripFixture([strip(), changed])
        let controller = WLEDController(transport: link)
        try await controller.refresh()
        let target = try #require(controller.endpoints.last)
        await #expect(throws: LightingError.self) {
            try await controller.apply(.init(brightness: 40), to: target, permitted: { true })
        }
        #expect(link.writes.isEmpty)
    }
}

@MainActor @Test func lightingWLEDNoRetryAfterTimeout() async throws {
    let link = StripFixture([strip(), strip()])
    link.loseReply = true
    let controller = WLEDController(transport: link)
    try await controller.refresh()
    let target = try #require(controller.endpoints.last)
    let result = try await controller.apply(.init(brightness: 40), to: target, permitted: { true })
    #expect(result.outcome == .unknown)
    #expect(controller.endpoints.isEmpty)
    #expect(link.writes.count == 1 && link.readCount == 3)
    link.responses = [strip(level: 102)]
    try await controller.refresh()
    #expect(controller.endpoints.last?.session != target.session)
    await #expect(throws: LightingError.self) {
        try await controller.apply(.init(brightness: 40), to: target, permitted: { true })
    }
    #expect(link.writes.count == 1)
}

@MainActor @Test func lightingWLEDReadbackDetectsOtherChanges() async throws {
    for changed in [strip(level: 102, master: 219), strip(level: 102, colour: "0,0,255"),
                    strip(level: 102, firstLevel: 23), strip(level: 102, fx: 1)] {
        let link = StripFixture([strip(), strip(), changed])
        let controller = WLEDController(transport: link)
        try await controller.refresh()
        let target = try #require(controller.endpoints.last)
        let result = try await controller.apply(.init(brightness: 40), to: target, permitted: { true })
        #expect(result.outcome == .failed)
        #expect(link.writes.count == 1)
    }
}

@MainActor @Test func lightingWLEDColourAndMasterAreSeparate() async throws {
    let blue = strip(colour: "0,0,255")
    let link = StripFixture([strip(), strip(), blue, blue, strip(master: 102, colour: "0,0,255")])
    link.loseReply = true
    let controller = WLEDController(transport: link)
    try await controller.refresh()
    let target = try #require(controller.endpoints.last)
    let colour = try await controller.apply(.init(colour: .rgb(0, 0, 255)), to: target, permitted: { true })
    #expect(colour.outcome == .confirmed)
    let master = try #require(controller.endpoints.first)
    let level = try await controller.apply(.init(brightness: 40), to: master, permitted: { true })
    #expect(level.outcome == .confirmed)
    let packets = link.writes.map { String(decoding: $0, as: UTF8.self) }
    #expect(packets == [#"{"seg":[{"col":[[0,0,255]],"id":2}],"udpn":{"nn":true},"v":true}"#,
                        #"{"bri":102,"udpn":{"nn":true},"v":true}"#])
}

@MainActor @Test func lightingProposalIsPrivateStrictAndRespectsOptOut() async throws {
    let studio = StudioLighting(amaran: Amaran(), demo: true, defaults: nil)
    await studio.ledlyd.scan()
    let device = try #require(studio.ledlyd.available.first)
    await studio.ledlyd.add(device)
    let key = try #require(studio.ledlyd.endpoints.first)
    studio.bind("key", to: key.id)
    let json = #"{"role":"key","power":null,"brightness":30,"kelvin":4500,"hue":null,"saturation":null,"rgb":null,"why":"balance"}"#
    func decode(_ value: String) throws -> ProposedLight {
        try JSONDecoder().decode(ProposedLight.self, from: Data(value.utf8))
    }
    let suggestion = try decode(json)
    #expect(studio.bindings["key"]?.allowsAI == true)
    _ = try studio.plan([suggestion], baseline: studio.aiBaseline)
    studio.allowAI(false, for: "key")
    let earlier = studio.baseline
    #expect(throws: LightingError.self) { try studio.plan([suggestion], baseline: earlier) }
    studio.allowAI(true, for: "key")
    #expect(!studio.advice.contains(key.name))
    #expect(!studio.schema.contains(key.id.device.rawValue))
    #expect(throws: LightingError.self) { try studio.plan([suggestion], baseline: earlier) }
    _ = try studio.plan([suggestion], baseline: studio.baseline)
    #expect(throws: LightingError.self) { try studio.plan([suggestion, suggestion], baseline: studio.baseline) }
    #expect(throws: LightingError.self) { try decode(json.replacingOccurrences(of: "4500", with: "4500,\"unknown\":2")) }
    #expect(throws: LightingError.self) { try decode(json.replacingOccurrences(of: "\"rgb\":null", with: "\"rgb\":[1,2,3]")) }
    studio.isLocked = { true }
    #expect(throws: LightingError.self) { try studio.plan([suggestion], baseline: studio.baseline) }
    let lamp = try #require(studio.ledlyd.lamps.first)
    #expect(lamp.adjust(.init(brightness: 40, kelvin: 4000)) == nil)
}

@MainActor @Test func lightingAmaranNeverConfirmsLastSentHSI() throws {
    let desktop = Amaran()
    desktop.lights = [Light(id: "Fake-1", name: "White", on: true, brightness: 10.5, kelvin: 4500,
                            color: true, hue: 190, saturation: 80)]
    desktop.state = .ready
    let target = try #require(desktop.endpoints.first)
    #expect(target.reading == .init(power: true, brightness: 10.5))
    #expect(!target.capabilities.verifiesHSI)
    try target.validate(.init(brightness: 20.1, colour: .hsi(hue: 300, saturation: 0)))
    #expect(throws: LightingError.self) { try target.validate(.init(brightness: 10.15)) }
    #expect(throws: LightingError.self) { try target.validate(.init(colour: .white(9000))) }
    desktop.close()
    #expect(desktop.endpoints.isEmpty)
}

@MainActor @Test func lightingRestorationRequiresFreshReadback() async throws {
    let initial = strip(), revised = strip(level: 102)
    let link = StripFixture([initial, initial, revised, revised, initial, revised])
    let controller = WLEDController(transport: link)
    try await controller.refresh()
    let studio = StudioLighting(amaran: Amaran(), demo: true, defaults: nil)
    studio.register(controller)
    let target = try #require(controller.endpoints.last)
    studio.bind("background", to: target.id)
    let plan = try studio.plan([.init(role: "background", change: .init(brightness: 40))])
    try await studio.apply(plan).requireSuccess()
    #expect(studio.canRestore)
    #expect(link.writes.count == 1)
    await studio.restore()
    #expect(controller.endpoints.last == target)
    #expect(!studio.canRestore)
    #expect(link.writes.count == 2)
    try await controller.refresh()
    await studio.restore()
    #expect(link.writes.count == 2)
}
