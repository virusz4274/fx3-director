import Foundation
import StudioCore

/// The advisor receives role aliases and typed readings only. It cannot pick
/// a transport, invoke a preset or bypass per-role permission.
struct ProposedLight: Decodable, Equatable {
    let request: SceneLight
    let why: String

    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    static let fields = ["role", "power", "brightness", "kelvin", "hue", "saturation", "rgb", "why"]
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        guard Set(c.allKeys.map(\.stringValue)) == Set(Self.fields) else {
            throw LightingError("Missing or unknown lighting field.")
        }
        func key(_ name: String) -> Key { Key(stringValue: name) }
        let role = try c.decode(String.self, forKey: key("role"))
        why = try c.decode(String.self, forKey: key("why"))
        let power = try c.decodeIfPresent(Bool.self, forKey: key("power"))
        let brightness = try c.decodeIfPresent(Double.self, forKey: key("brightness"))
        let kelvin = try c.decodeIfPresent(Int.self, forKey: key("kelvin"))
        let hue = try c.decodeIfPresent(Int.self, forKey: key("hue"))
        let saturation = try c.decodeIfPresent(Int.self, forKey: key("saturation"))
        let rgb = try c.decodeIfPresent([UInt8].self, forKey: key("rgb"))
        guard (hue == nil) == (saturation == nil), rgb == nil || rgb?.count == 3,
              [kelvin != nil, hue != nil, rgb != nil].filter({ $0 }).count <= 1 else {
            throw LightingError("Choose exactly one supported colour mode or leave colour unchanged.")
        }
        var colour = kelvin.map(LightColour.white)
        if let hue, let saturation { colour = .hsi(hue: hue, saturation: saturation) }
        if let rgb { colour = .rgb(rgb[0], rgb[1], rgb[2]) }
        let patch = LightPatch(power: power, brightness: brightness, colour: colour)
        guard !patch.isEmpty else { throw LightingError("Empty lighting request.") }
        request = .init(role: role, change: patch)
    }
}

extension StudioLighting {
    /// Temporary aliases never resolve a role in a saved scene. Keep disabled
    /// devices in the numbering so switching one off cannot retarget another.
    var aiBaseline: LightBaseline {
        let devices = endpoints
        guard profileFreshnessProblem == nil else { return .init(bindings: [:], endpoints: devices) }
        var aliases = bindings
        for (index, light) in devices.enumerated() where role(for: light.id) == nil {
            aliases["light\(index + 1)"] = LightBinding(endpoint: light.id, allowsAI: activeProfile.allowsAI(for: light.id))
        }
        return .init(bindings: aliases, endpoints: devices)
    }

    private var authorised: [(String, LightEndpoint)] {
        let now = aiBaseline
        guard !isLocked() else { return [] }
        return now.bindings.keys.sorted().compactMap { role in
            guard let endpoint = try? now.endpoint(for: role, automated: true), endpoint.blocked == nil else { return nil }
            return (role, endpoint)
        }
    }

    var advice: String {
        let devices = authorised
        guard !devices.isEmpty else { return "No lights authorised. Leave lights empty." }
        var lines = ["Use only these light roles. Set unchanged fields to null. Choose at most one colour mode per role."]
        for (role, light) in devices {
            let c = light.capabilities, current = light.reading
            var fields: [String] = []
            if c.power { fields.append("power \(current.power.map { $0 ? "on" : "off" } ?? "unknown")") }
            if let levels = c.intensity {
                fields.append("brightness \(current.brightness.map { String($0) } ?? "unknown")%, allowed \(levels.lowerBound)…\(levels.upperBound) step \(c.intensityStep)")
            }
            if let k = c.kelvin { fields.append("white \(k.lowerBound)…\(k.upperBound) K step \(c.kelvinStep)") }
            if let h = c.hue { fields.append("hue \(h.lowerBound)…\(h.upperBound) and saturation 0…100") }
            if c.rgb { fields.append("RGB 0…255") }
            if let colour = current.colour { fields.append("current colour \(colour)") }
            lines.append(role + " — " + fields.joined(separator: ", "))
        }
        return lines.joined(separator: "\n")
    }

    var schema: String {
        let devices = authorised
        let capabilities = devices.map { $0.1.capabilities }
        func field(_ type: String, _ supported: Bool) -> [String: Any] {
            if supported { return ["type": [type, "null"]] }
            return ["type": "null"]
        }
        var role: [String: Any] = ["type": "string"]
        if !devices.isEmpty { role["enum"] = devices.map { $0.0 } }
        var rgb = field("array", capabilities.contains(where: \.rgb))
        if capabilities.contains(where: \.rgb) {
            rgb["items"] = ["type": "integer", "minimum": 0, "maximum": 255] as [String: Any]
            rgb["minItems"] = 3
            rgb["maxItems"] = 3
        }
        let hasHSI = capabilities.contains { $0.hue != nil }
        let properties: [String: Any] = [
            "role": role, "power": field("boolean", capabilities.contains(where: \.power)),
            "brightness": field("number", capabilities.contains { $0.intensity != nil }),
            "kelvin": field("integer", capabilities.contains { $0.kelvin != nil }),
            "hue": field("integer", hasHSI), "saturation": field("integer", hasHSI),
            "rgb": rgb, "why": ["type": "string"]
        ]
        let item: [String: Any] = ["type": "object", "additionalProperties": false,
                                   "required": ProposedLight.fields, "properties": properties]
        let array: [String: Any] = ["type": "array", "items": item, "maxItems": devices.count]
        guard let json = try? JSONSerialization.data(withJSONObject: array, options: .sortedKeys) else {
            return #"{"type":"array","items":{"type":"null"},"maxItems":0}"#
        }
        return String(decoding: json, as: UTF8.self)
    }
}
