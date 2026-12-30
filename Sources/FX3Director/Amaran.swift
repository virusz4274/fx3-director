import Foundation
import StudioCore

struct Light: Identifiable, Equatable {
    let id: String
    var name: String
    var on: Bool?
    var brightness: Double?  // 0-100
    var kelvin: Int?
    var kelvinMin = 2700, kelvinMax = 6500
    var color = false          // can do full colour
    /// Last colour sent from here. The app can't report colour back, so nil means white or unknown.
    var hue: Int?, saturation: Int?
}

/// Talks to the amaran Desktop app on this Mac, which passes commands to the lights over Bluetooth.
/// The message format comes from the open-source amaran-light-cli, checked against amaran Desktop 1.3 with a Ray 360c.
@MainActor final class Amaran: ObservableObject {
    enum State: Equatable { case notInstalled, notRunning, noLights, ready, problem(String) }
    @Published var state: State = .notRunning
    @Published var lights: [Light] = []
    private var socket: URLSessionWebSocketTask?
    private var tail: Task<Void, Never>?
    private var poll: Task<Void, Never>?
    private var generation = UInt64.random(in: 1...UInt64.max)
    private var updating = Set<String>()
    private var connecting = false
    /// Set by tests to use a stand-in instead of searching for the app.
    var fixedPort: Int?

    func start() {
        poll?.cancel()
        poll = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if self.state != .ready { await self.connect() }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    func connect() async {
        guard !connecting, updating.isEmpty else { return }
        connecting = true
        defer { connecting = false }
        generation &+= 1
        let attempt = generation
        var ports = fixedPort.map { [$0] } ?? []
        if ports.isEmpty { ports = await Self.findPorts() }
        guard generation == attempt else { return }
        guard !ports.isEmpty else {
            lights = []
            let dirs = ["/Applications", NSHomeDirectory() + "/Applications"]
            let has = dirs.contains { d in ((try? FileManager.default.contentsOfDirectory(atPath: d)) ?? []).contains { $0.lowercased().hasPrefix("amaran") } }
            state = has ? .notRunning : .notInstalled
            return
        }
        for p in ports {
            guard generation == attempt else { return }
            socket?.cancel()
            socket = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:\(p)")!)
            socket?.resume()
            do { try await reload(); return } catch {
                guard generation == attempt else { return }
                state = .problem("Amaran's app is open but didn't answer: \(error.localizedDescription)")
            }
        }
    }

    func reload() async throws {
        let attempt = generation
        let r = try await call("get_device_list")
        var found: [Light] = []
        Self.walk(r["data"] as Any) { d in
            guard let id = d["node_id"] as? String, id.range(of: "^[A-Z0-9]+-[A-Z0-9]+$", options: [.regularExpression, .caseInsensitive]) != nil,
                  !found.contains(where: { $0.id == id }) else { return }
            found.append(Light(id: id, name: d["device_name"] as? String ?? d["name"] as? String ?? id))
        }
        for i in found.indices {
            if let c = try? await call("get_node_config", node: found[i].id) { Self.fill(&found[i], c["data"] as Any) }
            await readBack(&found[i])
        }
        guard generation == attempt, socket != nil else { throw LightingError("amaran disconnected.") }
        lights = found
        state = found.isEmpty ? .noLights : .ready
    }

    private func readBack(_ l: inout Light) async {
        // Missing replies must not turn old values into new confirmations.
        l.on = nil
        l.brightness = nil
        l.kelvin = nil
        for q in ["get_intensity", "get_cct", "get_sleep"] {
            guard let r = try? await call(q, node: l.id) else { continue }
            // Replies wrap the value: {"data": {"type": ..., "data": 80}}
            if let n = (r["data"] as? [String: Any])?["data"] as? NSNumber ?? r["data"] as? NSNumber {
                switch q {
                case "get_intensity": l.brightness = n.doubleValue / 10
                case "get_cct": l.kelvin = n.intValue
                default: l.on = !n.boolValue
                }
            } else { Self.fill(&l, r["data"] as Any) }
        }
    }

    /// Applies what is given, then returns what the light reports back.
    /// A saturation above zero means colour; otherwise the light is white at the given kelvin.
    @discardableResult func set(_ id: String, on: Bool? = nil, brightness: Double? = nil, kelvin: Int? = nil,
                                hue: Int? = nil, saturation: Int? = nil, explicitHSI: Bool = false,
                                expected: LightEndpoint? = nil,
                                permitted: @escaping @MainActor () -> Bool = { true }) async throws -> Light {
        guard !connecting, updating.insert(id).inserted else { throw LightingError("amaran is busy.") }
        defer { updating.remove(id) }
        let started = generation
        guard var l = lights.first(where: { $0.id == id }) else { throw CameraError("That light isn't connected.") }
        if let expected {
            await readBack(&l)
            guard started == generation, state == .ready, endpoint(l) == expected else {
                if started == generation, let i = lights.firstIndex(where: { $0.id == id }) { lights[i] = l }
                throw LightingError("amaran changed before the edit. Refresh and try again.")
            }
        }
        func send(_ type: String, _ args: [String: Any]) async throws {
            try Task.checkCancellation()
            guard started == generation, permitted() else { throw LightingError("Light controls are locked.") }
            _ = try await call(type, node: id, args: args, permitted: permitted)
        }
        if let on { try await send("set_sleep", ["sleep": !on]) }
        let level = brightness.map { Int((min(100, max(0, $0)) * 10).rounded()) } // the app counts in tenths of a percent
        if l.color, let hue, let saturation, saturation > 0 || explicitHSI {
            guard let intensity = level ?? l.brightness.map({ Int(($0 * 10).rounded()) }) else {
                throw LightingError("Read the light's brightness before changing colour.")
            }
            try await send("set_hsi", ["hue": ((hue % 360) + 360) % 360, "sat": min(100, saturation), "intensity": intensity])
            l.hue = hue; l.saturation = min(100, saturation)
        } else if let kelvin {
            l.hue = nil; l.saturation = nil
            var a: [String: Any] = ["cct": min(l.kelvinMax, max(l.kelvinMin, kelvin))]
            if let level { a["intensity"] = level }
            try await send("set_cct", a)
        } else if let level { try await send("set_intensity", ["intensity": level]) }
        try? await Task.sleep(for: .milliseconds(250))
        await readBack(&l)
        guard generation == started, state == .ready else { throw CameraError("amaran disconnected.") }
        if let i = lights.firstIndex(where: { $0.id == id }) { lights[i] = l }
        return l
    }

    // MARK: Wire

    /// One command at a time, each waiting for its own answer.
    private func call(_ type: String, node: String? = nil, args: [String: Any] = [:],
                      permitted: @escaping @MainActor () -> Bool = { true }) async throws -> [String: Any] {
        let before = tail
        let attempt = generation
        let t = Task { () throws -> [String: Any] in
            await before?.value
            try Task.checkCancellation()
            guard self.generation == attempt, permitted() else { throw LightingError("amaran session changed.") }
            return try await self.exchange(type, node, args)
        }
        tail = Task { _ = try? await t.value }
        return try await withTaskCancellationHandler { try await t.value } onCancel: { t.cancel() }
    }

    private func exchange(_ type: String, _ node: String?, _ args: [String: Any]) async throws -> [String: Any] {
        guard let s = socket else { throw CameraError("Amaran's app isn't connected.") }
        var m: [String: Any] = ["version": 1, "client_id": "fx3_director", "type": type, "action": type, "args": args, "request": ["type": type]]
        if let node { m["node_id"] = node }
        let text = String(decoding: try JSONSerialization.data(withJSONObject: m), as: UTF8.self)
        let timer = Task { try await Task.sleep(for: .seconds(3)); s.cancel() }
        defer { timer.cancel() }
        do {
            try await s.send(.string(text))
            while true {
                let raw: Data
                switch try await s.receive() { case .string(let t): raw = Data(t.utf8); case .data(let d): raw = d; @unknown default: continue }
                guard let o = try? JSONSerialization.jsonObject(with: raw) as? [String: Any], o["code"] != nil else { continue } // status pushes
                let req = o["request"] as? [String: Any]
                let names = [o["action"], o["type"], req?["type"], req?["action"]].compactMap { $0 as? String }
                guard names.isEmpty || names.contains(type) else { continue }
                if let c = o["code"] as? Int, c != 0 { throw LightRefused(text: "The light refused \(type): \(o["message"] as? String ?? "code \(c)")") }
                return o
            }
        } catch let e as LightRefused { throw e } catch {
            if socket === s {
                socket = nil
                if state == .ready { state = .problem("Lost the connection to Amaran's app.") }
            }
            throw CameraError("no reply from Amaran's app")
        }
    }
    private struct LightRefused: LocalizedError { let text: String; var errorDescription: String? { text } }

    private static func walk(_ v: Any, _ f: ([String: Any]) -> Void) {
        if let d = v as? [String: Any] { f(d); d.values.forEach { walk($0, f) } }
        if let a = v as? [Any] { a.forEach { walk($0, f) } }
    }
    private static func fill(_ l: inout Light, _ v: Any) {
        var c = l
        walk(v) { d in
            if let n = d["intensity"] as? NSNumber { c.brightness = n.doubleValue / 10 }
            if let n = d["cct"] as? NSNumber, n.intValue >= 1000 { c.kelvin = n.intValue }
            if let b = d["sleep"] as? NSNumber { c.on = !b.boolValue }
            if let b = d["hsi_support"] as? Bool { c.color = b }
            if let n = (d["product_cct_min"] ?? d["cct_min"]) as? NSNumber, n.intValue >= 1000 { c.kelvinMin = n.intValue }
            if let n = (d["product_cct_max"] ?? d["cct_max"]) as? NSNumber, n.intValue >= 1000 { c.kelvinMax = n.intValue }
        }
        l = c
    }

    /// Ports on this Mac that the amaran app itself is listening on.
    private static func findPorts() async -> [Int] {
        await Task.detached {
            let p = Process(), o = Pipe()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
            p.arguments = ["-nP", "-iTCP", "-sTCP:LISTEN"]
            p.standardOutput = o; p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return [] }
            let d = o.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
            let ports = String(decoding: d, as: UTF8.self).split(separator: "\n").filter { $0.lowercased().hasPrefix("amaran") }
                .compactMap { l in l.split(separator: " ").first { $0.contains(":") && Int($0.split(separator: ":").last ?? "") != nil }.flatMap { Int($0.split(separator: ":").last!) } }
            return Array(Set(ports)).sorted()
        }.value
    }
}

extension Amaran: LightSession {
    private func endpoint(_ light: Light) -> LightEndpoint {
        let kelvin = light.kelvinMin <= light.kelvinMax ? light.kelvinMin...light.kelvinMax : nil
        // Desktop returns the inactive CCT in HSI mode. Never save that number
        // as the current colour, or invent a confirmed hue from the last send.
        let colour = light.hue == nil ? light.kelvin.map(LightColour.white) : nil
        return LightEndpoint(
            session: SessionID(device: DeviceID("amaran.\(light.id)"), generation: generation),
            name: light.name,
            reading: .init(power: light.on, brightness: light.brightness, colour: colour),
            capabilities: .init(power: light.on != nil, intensity: light.brightness == nil ? nil : 0...100,
                                intensityStep: 0.1, kelvin: light.kelvin == nil ? nil : kelvin,
                                hue: light.color && light.brightness != nil ? 0...359 : nil, verifiesHSI: false))
    }

    var endpoints: [LightEndpoint] {
        state == .ready && !connecting ? lights.map(endpoint) : []
    }

    func apply(_ change: LightPatch, to target: LightEndpoint,
               permitted: @escaping @MainActor () -> Bool) async throws -> LightReceipt {
        try target.validate(change)
        guard let node = lights.first(where: { endpoint($0) == target }), permitted() else {
            throw LightingError("amaran light has changed.")
        }
        var kelvin: Int?, hue: Int?, saturation: Int?
        switch change.colour {
        case .white(let k): kelvin = k
        case .hsi(let h, let s): hue = h; saturation = s
        case nil: break
        default: throw LightingError("Unsupported amaran colour.")
        }
        let light = try await set(node.id, on: change.power, brightness: change.brightness, kelvin: kelvin,
                                  hue: hue, saturation: saturation, explicitHSI: hue != nil, expected: target,
                                  permitted: permitted)
        let after = endpoint(light)
        var verifiable = change
        if hue != nil { verifiable.colour = nil }
        guard verifiable.previousValues(in: after.reading) == verifiable else {
            return .init(.failed, observed: after, detail: "amaran did not confirm all requested fields.")
        }
        if hue != nil {
            return .init(.acknowledged, observed: after, detail: "amaran accepted the colour but cannot verify HSI.")
        }
        return .init(.confirmed, observed: after, detail: "Confirmed by amaran.")
    }

    func close() {
        generation &+= 1
        poll?.cancel()
        poll = nil
        socket?.cancel()
        socket = nil
        lights = []
        state = .notRunning
    }
}
