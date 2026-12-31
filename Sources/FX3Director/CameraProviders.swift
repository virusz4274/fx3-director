import Foundation
import StudioCore

/// Registration is the only place a new tether model needs to join the studio.
/// Existing saved looks still use the legacy display name at the file boundary.
struct CameraSource: Identifiable, Hashable {
    let id: String
    let rawValue: String
    let model: TetherModel?
    let colour: CameraColour
    let preferenceSuffix: String
    let advice: String
    let prefersOBS: Bool
    let supportsDemo: Bool

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    init(id: String, name: String, model: TetherModel?, colour: CameraColour = .neutral,
         preferenceSuffix: String? = nil, advice: String = "", prefersOBS: Bool = false, supportsDemo: Bool = false) {
        self.id = id
        rawValue = name
        self.model = model
        self.colour = colour
        self.preferenceSuffix = preferenceSuffix ?? "." + id
        self.advice = advice
        self.prefersOBS = prefersOBS
        self.supportsDemo = supportsDemo
    }

    static let sony = Self(id: "sony.fx3", name: "Sony FX3", model: nil, colour: .sony,
                           preferenceSuffix: "", advice: """
        The camera is a Sony FX3, full frame, with no built-in ND filter and clean at high ISO.
        On a standard body PP11 is S-Cinetone, which looks finished in camera. PP8 and PP9 are S-Log3, \
        which looks flat and grey in the live picture, needs grading later, and wants about 1.5 stops over a normal meter reading. \
        Prefer S-Cinetone unless the user asks to grade. If PP8 and PP9 are absent, ask the person to use Log Shooting on the camera. \
        Off means the camera's standard look. Do not mistake a log picture for bad contrast. \
        Clean base ISOs are 100 and 2000 in S-Cinetone, 800 and 12800 in S-Log3.
        """, prefersOBS: true, supportsDemo: true)
    static let fuji = Self(id: "fuji.xs20", name: TetherModel.xS20.name, model: .xS20, colour: .fuji,
                           preferenceSuffix: ".fujifilm", advice: """
        The camera is a Fujifilm X-S20 in movie mode. The profile field is film simulation.
        Only change available settings using the exact names and units shown. Keep the film simulation unless asked.
        Select Kelvin white balance before changing temperature. USB preview pauses during camera recording.
        Never infer recording status, clip quality or critical focus from a preview.
        """, supportsDemo: true)

    /// A scene keeps its camera model even on a Mac missing the optional bridge.
    static let sceneSources = [sony, fuji, blackmagic]

    static var allCases: [Self] {
        var entries = sceneSources.filter { $0 != .blackmagic || BlackmagicRuntime.locate() != nil }
        if let provider = GPhotoCamera.configured { entries.append(provider) }
        return entries
    }
}

extension Setting {
    /// Legacy script and recipe keys mapped to the common camera fields.
    var tetherID: String {
        switch self {
        case .mode: return "program"
        case .profile: return "filmSimulation"
        case .iris: return "aperture"
        case .wb: return "whiteBalance"
        default: return rawValue
        }
    }
}

extension CameraReadout {
    var key: String {
        switch id {
        case "iris": return "aperture"
        case "wb": return "whiteBalance"
        case "mode": return "program"
        default: return id
        }
    }

    func option(_ label: String) -> CameraOption? {
        guard !["—", "--", ""].contains(label) else { return nil }
        let value: CameraValue
        switch key {
        case "iso":
            if label == "Auto" { value = .auto }
            else if let iso = Int(label), iso > 0 { value = .iso(iso) }
            else { return nil }
        case "kelvin":
            guard label.hasSuffix("K"), let k = Int(label.dropLast().trimmingCharacters(in: .whitespaces)), k > 0 else { return nil }
            value = .kelvin(k)
        case "aperture":
            guard label.hasPrefix("f/"), let f = Double(label.dropFirst(2)), f.isFinite, f > 0 else { return nil }
            value = .aperture(f)
        case "shutter":
            let fraction = label.components(separatedBy: " ").first?.split(separator: "/") ?? []
            if fraction.count == 2, let n = Int(fraction[0]), let d = Int(fraction[1]), n > 0, d > 0 {
                value = .shutter(numerator: n, denominator: d)
            } else if label == "Auto" { value = .auto }
            else { value = .choice(label) }
        case "compensation":
            guard label.hasSuffix(" EV"), let ev = Double(label.dropLast(3)), ev.isFinite else { return nil }
            value = .exposureEV(ev)
        default: value = .choice(label)
        }
        return CameraOption(token: label, value: value)
    }

    var descriptor: CameraField {
        CameraField(key: key, reading: option(value), choices: choices.compactMap(option),
                    lockReason: choices.isEmpty ? "Read only in the current mode." : nil)
    }
}

@MainActor protocol StudioCameraAdapter: AnyObject {
    var sessionID: UUID { get }
    var localIdentity: String? { get }
    var recordingSince: Date? { get }
    var recordingUnknown: Bool { get }
    var canRecord: Bool { get }
    var supportsPreview: Bool { get }
    var demo: Bool { get }
    var busy: Bool { get }
    var link: Link { get }
    var controlRows: [CameraReadout] { get }
    var battery: Int? { get }
    var minutesLeft: Int? { get }
    func requestPreview(_ wanted: Bool)
    func write(_ field: CameraReadout, to target: String, onSend: CameraWriteCheck?) async throws -> String
    func beginTake() async throws
    func endTake() async throws
    func disconnect()
    func drain() async
}

extension SonyCamera: StudioCameraAdapter {
    var busy: Bool { changingMovie }
    var canRecord: Bool { isReady && props[Code.recState] != nil && !recordingUnknown }
    var supportsPreview: Bool { isReady }
    var controlRows: [CameraReadout] {
        Setting.allCases.map { key in
            let offered = options(key).filter { key != .mode || $0.hasPrefix("Movie") || $0 == "S&Q" }
            return CameraReadout(id: key.rawValue, title: key.title, value: value(key), choices: offered)
        }
    }
    func requestPreview(_ wanted: Bool) { wantsLiveView = wanted }
    func write(_ field: CameraReadout, to target: String, onSend: CameraWriteCheck?) async throws -> String {
        guard let key = Setting(rawValue: field.id) else { throw CameraCommandError.unsupportedChoice }
        return try await set(key, to: target, exact: true, onSend: onSend)
    }
    func beginTake() async throws { try await startRecording() }
    func endTake() async throws { try await stopRecording() }
    func disconnect() { suspend() }
}

extension TetherController: StudioCameraAdapter {
    var busy: Bool { applying || phase == .closing }
    var link: Link {
        switch phase {
        case .idle: return problem.map(Link.problem) ?? .searching
        case .ready: return .ready(name + (demo ? " demo" : ""))
        case .closing, .connecting: return .connecting(name)
        }
    }
    var controlRows: [CameraReadout] { values.filter { $0.id != "battery" && $0.id != "remaining" } }
    var battery: Int? {
        guard let raw = values.first(where: { $0.id == "battery" })?.value, raw.last == "%",
              let value = Int(raw.dropLast()), (0...100).contains(value) else { return nil }
        return value
    }
    var minutesLeft: Int? {
        guard let raw = values.first(where: { $0.id == "remaining" })?.value else { return nil }
        let parts = raw.split(separator: ":").compactMap { Int($0) }
        guard parts.count == 3, (0...99).contains(parts[0]), (0...59).contains(parts[1]),
              (0...59).contains(parts[2]) else { return nil }
        return parts[0] * 60 + parts[1]
    }
    func write(_ field: CameraReadout, to target: String, onSend: CameraWriteCheck?) async throws -> String {
        try await set(field, to: target, onSend: onSend)
    }
    func beginTake() async throws { try await record(true) }
    func endTake() async throws { try await record(false) }
    func drain() async { await shutdown() }
}
