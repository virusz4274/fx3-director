import Foundation

/// Intensity is always a percentage. Omitted fields mean "leave alone".
/// Zero saturation is still an HSI command. It never selects white mode.
public enum LightColour: Codable, Equatable, Sendable {
    case white(Int)
    case hsi(hue: Int, saturation: Int)
    case rgb(UInt8, UInt8, UInt8)
    case rgbw(UInt8, UInt8, UInt8, UInt8)
}

public struct LightPatch: Codable, Equatable, Sendable {
    public var power: Bool?
    public var brightness: Double?
    public var colour: LightColour?

    public init(power: Bool? = nil, brightness: Double? = nil, colour: LightColour? = nil) {
        self.power = power
        self.brightness = brightness
        self.colour = colour
    }

    public var isEmpty: Bool { power == nil && brightness == nil && colour == nil }

    /// Limit a previous observation to fields touched by this request.
    public func previousValues(in observation: Self) -> Self {
        .init(power: power == nil ? nil : observation.power,
              brightness: brightness == nil ? nil : observation.brightness,
              colour: colour == nil ? nil : observation.colour)
    }
}

public struct SceneLight: Codable, Equatable, Sendable {
    public let role: String
    public let change: LightPatch
    public let required: Bool

    public init(role: String, change: LightPatch, required: Bool = true) {
        self.role = role
        self.change = change
        self.required = required
    }

    public static func legacy(brightness: Double, kelvin: Int, hue: Int, saturation: Int) -> Self {
        // Only the legacy format encoded power and mode in these fields.
        let colour: LightColour = saturation > 0 ? .hsi(hue: hue, saturation: saturation) : .white(kelvin)
        let patch = brightness == 0 ? LightPatch(power: false) : LightPatch(brightness: brightness, colour: colour)
        return .init(role: "key", change: patch, required: false)
    }
}

/// Keep private device identifiers out of the portable scene.
public struct LightBinding: Codable, Equatable, Sendable {
    public let endpoint: EndpointID
    public var allowsAI: Bool

    public init(endpoint: EndpointID, allowsAI: Bool = false) {
        self.endpoint = endpoint
        self.allowsAI = allowsAI
    }
}

public struct LightCapabilities: Equatable, Sendable {
    public let power: Bool
    public let intensity: ClosedRange<Double>?
    public let intensityStep: Double
    public let kelvin: ClosedRange<Int>?
    public let kelvinStep: Int
    public let hue: ClosedRange<Int>?
    public let verifiesHSI: Bool
    public let rgb: Bool
    public let rgbw: Bool

    public init(power: Bool = false, intensity: ClosedRange<Double>? = nil, intensityStep: Double = 1,
                kelvin: ClosedRange<Int>? = nil, kelvinStep: Int = 1, hue: ClosedRange<Int>? = nil,
                verifiesHSI: Bool = true, rgb: Bool = false, rgbw: Bool = false) {
        self.power = power
        self.intensity = intensity
        self.intensityStep = intensityStep
        self.kelvin = kelvin
        self.kelvinStep = kelvinStep
        self.hue = hue
        self.verifiesHSI = verifiesHSI
        self.rgb = rgb
        self.rgbw = rgbw
    }

    public func validate(_ change: LightPatch) throws {
        guard !change.isEmpty else { throw LightingError("Empty lighting request.") }
        if change.power != nil, !power { throw LightingError("Power control is unavailable.") }
        if let value = change.brightness {
            guard let intensity, intensity.contains(value), (0...100).contains(value), intensityStep > 0 else {
                throw LightingError("Unsupported brightness.")
            }
            let count = (value - intensity.lowerBound) / intensityStep
            guard count.isFinite, abs(count - count.rounded()) < 0.000001 else {
                throw LightingError("Unsupported brightness step.")
            }
        }
        switch change.colour {
        case .white(let k):
            guard let kelvin, kelvin.contains(k), kelvinStep > 0,
                  (k - kelvin.lowerBound).isMultiple(of: kelvinStep) else {
                throw LightingError("Unsupported white temperature.")
            }
        case .hsi(let h, let s):
            guard hue?.contains(h) == true, (0...100).contains(s) else { throw LightingError("Unsupported HSI colour.") }
        case .rgb:
            guard rgb else { throw LightingError("RGB is unavailable.") }
        case .rgbw:
            guard rgbw else { throw LightingError("RGBW is unavailable.") }
        case nil: break
        }
    }
}

public struct LightingError: LocalizedError, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// A snapshot contains only device readings. The latest requested values and
/// values acknowledged without readback belong to the command result.
public struct LightEndpoint: Identifiable, Equatable, Sendable {
    public let id: EndpointID
    public let session: SessionID
    public let name: String
    public let reading: LightPatch
    public let capabilities: LightCapabilities
    public let blocked: String?

    public init(session: SessionID, channel: String = "main", name: String, reading: LightPatch,
                capabilities: LightCapabilities, blocked: String? = nil) {
        id = EndpointID(device: session.device, channel: channel)
        self.session = session
        self.name = name
        self.reading = reading
        self.capabilities = capabilities
        self.blocked = blocked
    }

    public func validate(_ change: LightPatch) throws {
        if let blocked { throw LightingError(blocked) }
        try capabilities.validate(change)
    }
}

public enum LightOutcome: Equatable, Sendable {
    case confirmed, acknowledged, skipped, rejected, failed, unknown
}

public struct LightReceipt: Equatable, Sendable {
    public let outcome: LightOutcome
    public let observed: LightEndpoint?
    public let detail: String
    public init(_ outcome: LightOutcome, observed: LightEndpoint? = nil, detail: String) {
        self.outcome = outcome
        self.observed = observed
        self.detail = detail
    }
}

/// One adapter can own a shared transport (for example, a strip controller).
/// Call permitted again immediately before each mutating transport operation.
@MainActor public protocol LightSession: AnyObject {
    var endpoints: [LightEndpoint] { get }
    func apply(_ change: LightPatch, to target: LightEndpoint,
               permitted: @escaping @MainActor () -> Bool) async throws -> LightReceipt
    func close()
}
