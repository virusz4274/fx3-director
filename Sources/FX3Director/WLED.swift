import Foundation
import StudioCore

/// Only explicit RFC 1918 IPv4 addresses on the trusted LAN. No discovery,
/// credentials, DNS lookups, redirects, proxies or persistent URL cache.
protocol WLEDTransport: AnyObject {
    func read() async throws -> Data
    func write(_ body: Data) async throws
    func close()
}

private final class WLEDHTTP: NSObject, WLEDTransport, URLSessionTaskDelegate, @unchecked Sendable {
    let host: URL
    private var session: URLSession!
    static func hostURL(_ address: String) throws -> URL {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        let bytes = parts.compactMap { UInt8($0) }
        guard bytes.count == 4, bytes.map(String.init).joined(separator: ".") == address,
              bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1])) ||
                (bytes[0] == 192 && bytes[1] == 168),
              bytes[3] != 255, let url = URL(string: "http://\(address)") else {
            throw LightingError("Enter a private IPv4 address, without a port or path.")
        }
        return url
    }

    init(address: String) throws {
        host = try Self.hostURL(address)
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 8
        config.connectionProxyDictionary = [:]
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    private func send(_ body: Data?) async throws -> Data {
        var request = URLRequest(url: host.appendingPathComponent(body == nil ? "json" : "json/state"))
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (bytes, response) = try await session.bytes(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw LightingError("WLED refused the request.") }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 512 * 1024 else { throw LightingError("Unexpected WLED response size.") }
            data.append(byte)
        }
        return data
    }

    func read() async throws -> Data { try await send(nil) }
    func write(_ body: Data) async throws { _ = try await send(body) }
    func close() { session.invalidateAndCancel() }
}

/// Local connection hints only. A controller must provide a fresh document
/// with the saved physical identity before any endpoints can be registered.
struct SavedWLED: Codable, Equatable, Identifiable {
    static let key = "StudioLighting.wled.v1"
    let id: DeviceID
    let address: String
    var label: String { "WLED · \(id.rawValue.suffix(4))" }

    static func load(_ defaults: UserDefaults?) throws -> [Self] {
        guard let defaults, defaults.object(forKey: key) != nil else { return [] }
        guard let data = defaults.data(forKey: key),
              let records = try? JSONDecoder().decode([Self].self, from: data),
              Set(records.map(\.id)).count == records.count,
              Set(records.map(\.address)).count == records.count,
              records.allSatisfy({ item in
                  (try? WLEDHTTP.hostURL(item.address)) != nil &&
                  item.id.rawValue.range(of: #"^wled\.[0-9a-f]{12}$"#, options: .regularExpression) != nil &&
                  item.id.rawValue != "wled.000000000000"
              }) else { throw LightingError("Couldn’t read saved WLED controllers.") }
        return records
    }
}

/// Only the fields relevant to safe solid-colour control are writable. The
/// controller's configuration, segment bounds and effects remain read-only.
private struct WLEDDocument: Decodable, Equatable {
    struct Info: Decodable, Equatable {
        struct LEDs: Decodable, Equatable {
            let count: Int
            let seglc: [Int]?
            let matrix: Matrix?
            struct Matrix: Decodable, Equatable { let w, h: Int }
        }
        let ver, mac: String
        let live: Bool
        let leds: LEDs
    }

    struct State: Decodable, Equatable {
        struct UDP: Decodable, Equatable { let send: Bool }
        struct Segment: Decodable, Equatable {
            let id, start, stop: Int
            let on: Bool
            let bri: UInt8
            let col: [[UInt8]]
            let fx: Int
            let frz: Bool?
            let startY, stopY: Int?
            let grp, spc, of: Int?
            var channel: String { "seg.\(id).\(start).\(stop)" }
            var rgb: LightColour? {
                guard let first = col.first, first.count == 3 || (first.count == 4 && first[3] == 0) else { return nil }
                return .rgb(first[0], first[1], first[2])
            }
        }
        let on: Bool
        let bri: UInt8
        let transition, playlist: Int
        let udpn: UDP
        let seg: [Segment]
    }

    let info: Info
    let state: State
    var identity: DeviceID { DeviceID("wled." + info.mac.lowercased()) }

    init(data: Data) throws {
        guard let doc = try? JSONDecoder().decode(Self.self, from: data),
              doc.info.mac.range(of: "^[a-fA-F0-9]{12}$", options: .regularExpression) != nil,
              doc.info.mac != "000000000000", !doc.info.ver.isEmpty,
              doc.info.leds.count > 0, !doc.state.seg.isEmpty,
              Set(doc.state.seg.map(\.id)).count == doc.state.seg.count,
              doc.state.seg.allSatisfy({ $0.id >= 0 && $0.start >= 0 && $0.stop > $0.start && $0.stop <= doc.info.leds.count }) else {
            throw LightingError("WLED identity or segment layout could not be verified.")
        }
        self = doc
    }

    private var blocked: String? {
        if info.live { return "Realtime input controls this WLED device." }
        if state.playlist != -1 { return "Stop the WLED playlist first." }
        if state.udpn.send { return "Disable outgoing WLED sync before editing." }
        if !(0...50).contains(state.transition) { return "Choose a WLED transition of five seconds or less." }
        if info.leds.matrix != nil || state.seg.contains(where: { ($0.startY ?? 0) != 0 || ($0.stopY ?? 1) != 1 }) {
            return "Only linear WLED strips are supported."
        }
        let sorted = state.seg.sorted { $0.start < $1.start }
        if zip(sorted, sorted.dropFirst()).contains(where: { $0.stop > $1.start }) { return "WLED segments overlap." }
        return nil
    }

    private func supportsRGB(_ seg: State.Segment) -> Bool {
        guard let flags = info.leds.seglc, flags.indices.contains(seg.id), flags[seg.id] == 1 else { return false }
        return seg.rgb != nil
    }

    // A tenth of a percent preserves every 8-bit brightness value on recall.
    static func percent(_ byte: UInt8) -> Double { (Double(byte) * 1000 / 255).rounded() / 10 }
    static func level(_ value: Double) -> UInt8 { UInt8((value * 255 / 100).rounded()) }

    func endpoints(generation: UInt64) -> [LightEndpoint] {
        let session = SessionID(device: identity, generation: generation)
        let master = LightEndpoint(session: session, name: "WLED master",
                                   reading: .init(power: state.on, brightness: Self.percent(state.bri)),
                                   capabilities: .init(power: true, intensity: 0.4...100, intensityStep: 0.1),
                                   blocked: blocked)
        return [master] + state.seg.map { seg in
            let rgb = supportsRGB(seg)
            let reason = seg.fx == 0 && seg.frz != true ? nil : "Select a solid, unfrozen WLED segment first."
            return LightEndpoint(session: session, channel: seg.channel, name: "WLED segment \(seg.id)",
                                 reading: .init(power: seg.on, brightness: Self.percent(seg.bri), colour: rgb ? seg.rgb : nil),
                                 capabilities: .init(power: true, intensity: 0.4...100, intensityStep: 0.1, rgb: rgb),
                                 blocked: blocked ?? reason)
        }
    }

    func payload(_ patch: LightPatch, for endpoint: LightEndpoint) throws -> Data? {
        try endpoint.validate(patch)
        let seg = state.seg.first { $0.channel == endpoint.id.channel }
        guard endpoint.id.channel == "main" || seg != nil else { throw LightingError("WLED segment changed.") }
        let powered = seg?.on ?? state.on
        var delta: [String: Any] = [:]
        if let power = patch.power, power != powered { delta["on"] = power }
        if let percent = patch.brightness, Self.level(percent) != (seg?.bri ?? state.bri) {
            guard patch.power == true || powered || patch.power == false else {
                throw LightingError("Turn this WLED endpoint on before adjusting brightness.")
            }
            delta["bri"] = Self.level(percent)
            // WLED treats a positive brightness as an implicit power-on.
            if patch.power == false { delta["on"] = false }
        }
        if case let .rgb(r, g, b) = patch.colour, seg?.rgb != patch.colour {
            delta["col"] = [[r, g, b]]
        }
        guard !delta.isEmpty else { return nil }
        if let seg {
            delta["id"] = seg.id
            delta = ["seg": [delta]]
        }
        delta["udpn"] = ["nn": true]
        delta["v"] = true
        return try JSONSerialization.data(withJSONObject: delta, options: .sortedKeys)
    }

    /// Verify the target plus all unaffected master and segment fields.
    func verifies(_ patch: LightPatch, target: LightEndpoint, before: Self) -> Bool {
        guard info == before.info, blocked == nil, state.seg.count == before.state.seg.count,
              state.udpn == before.state.udpn, state.transition == before.state.transition else { return false }
        let master = target.id.channel == "main" ? patch : LightPatch()
        guard state.on == (master.power ?? before.state.on),
              state.bri == (master.brightness.map(Self.level) ?? before.state.bri) else { return false }
        for seg in state.seg {
            guard let old = before.state.seg.first(where: { $0.id == seg.id }) else { return false }
            if seg.channel != target.id.channel {
                if seg != old { return false }
                continue
            }
            guard old.channel == seg.channel, old.fx == seg.fx, old.frz == seg.frz, old.grp == seg.grp,
                  old.spc == seg.spc, old.of == seg.of, old.startY == seg.startY, old.stopY == seg.stopY,
                  seg.on == (patch.power ?? old.on), seg.bri == (patch.brightness.map(Self.level) ?? old.bri),
                  seg.col.dropFirst() == old.col.dropFirst(),
                  patch.colour.map({ seg.rgb == $0 }) ?? (seg.col == old.col) else { return false }
        }
        return true
    }
}

@MainActor final class WLEDController: LightSession, Identifiable {
    let id = UUID()
    private let transport: any WLEDTransport
    private var latest: WLEDDocument?
    private(set) var identity: DeviceID?
    private var generation = UInt64.random(in: 1...UInt64.max)
    private var closed = false
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    var changed: (() -> Void)?
    var endpoints: [LightEndpoint] { latest?.endpoints(generation: generation) ?? [] }
    var firmware: String? { latest?.info.ver }

    convenience init(address: String) throws { try self.init(transport: WLEDHTTP(address: address)) }
    init(transport: any WLEDTransport) { self.transport = transport }

    private func serial<T>(_ operation: () async throws -> T) async throws -> T {
        guard !closed, waiters.count < 8 else { throw LightingError("WLED is busy or disconnected.") }
        if busy { await withCheckedContinuation { waiters.append($0) } }
        busy = true
        defer {
            if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
        }
        try Task.checkCancellation()
        guard !closed else { throw LightingError("WLED disconnected.") }
        return try await operation()
    }

    private func read() async throws -> WLEDDocument {
        do {
            let doc = try WLEDDocument(data: await transport.read())
            guard !closed, identity == nil || identity == doc.identity else {
                throw LightingError("The WLED controller changed. Reconnect and check assignments.")
            }
            if latest?.info.ver != doc.info.ver || latest?.state.seg.map(\.channel) != doc.state.seg.map(\.channel) {
                generation &+= 1
            }
            identity = doc.identity
            latest = doc
            changed?()
            return doc
        } catch {
            latest = nil
            generation &+= 1
            changed?()
            throw (error as? LightingError) ?? LightingError("Cannot reach WLED. Check local network access and reconnect.")
        }
    }

    func refresh() async throws { _ = try await serial { try await read() } }

    func apply(_ change: LightPatch, to target: LightEndpoint,
               permitted: @escaping @MainActor () -> Bool) async throws -> LightReceipt {
        try target.validate(change)
        return try await serial {
            guard let previous = latest, endpoints.contains(target), permitted() else {
                throw LightingError("Refresh WLED before editing.")
            }
            let before = try await read()
            guard before == previous, endpoints.contains(target), permitted() else {
                throw LightingError("WLED changed outside the studio. Check the new readings.")
            }
            guard let body = try before.payload(change, for: target) else {
                return .init(.confirmed, observed: target, detail: "Already set on WLED.")
            }
            try Task.checkCancellation()
            // An ambiguous POST is never retried. A new GET is the only
            // authority, including after a timeout or cancellation.
            do { try await transport.write(body) } catch { }
            let after: WLEDDocument
            do {
                try await Task.sleep(for: .milliseconds(before.state.transition * 100 + 50))
                after = try await read()
            } catch {
                latest = nil
                generation &+= 1
                changed?()
                return .init(.unknown, detail: "Check the light and reconnect to WLED. No edit was replayed.")
            }
            let observed = endpoints.first { $0.id == target.id }
            guard target.session.generation == generation, after.verifies(change, target: target, before: before) else {
                return .init(.failed, observed: observed, detail: "WLED state differs from the requested change.")
            }
            return .init(.confirmed, observed: observed, detail: "Confirmed by WLED.")
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        generation &+= 1
        latest = nil
        transport.close()
        changed?()
    }
}
