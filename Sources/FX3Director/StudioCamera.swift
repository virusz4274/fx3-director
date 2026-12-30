import Foundation
import Combine

enum CameraSource: String, CaseIterable {
    case sony = "Sony FX3"
    case fuji = "Fujifilm X-S20"
}

extension Setting {
    /// The Director speaks in setting names. Drivers own wire IDs and labels.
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

/// One camera owns the main viewer and every manual, voice or Director action.
@MainActor final class Camera: ObservableObject {
    @Published private(set) var source = CameraSource.sony
    @Published private(set) var switching = false
    private let sony: SonyCamera
    let tether = TetherController()
    let frames: FrameStore
    private var observers = Set<AnyCancellable>()
    private var autoDetect = true
    private let simulatedOnly: Bool

    init(frames: FrameStore, simulatedOnly: Bool = false) {
        self.frames = frames
        self.simulatedOnly = simulatedOnly
        sony = SonyCamera(frames: frames)
        sony.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &observers)
        tether.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &observers)
        tether.frames.onChange = { [weak self] frame in
            guard let self, isFuji, wantsLiveView else { return }
            if let frame { frames.push(frame) } else { frames.clear() }
        }
        sony.onFuji = { [weak self] in
            guard let self, autoDetect, !switching, !isFuji, !sony.demo, !sony.isReady, wantsLiveView else { return }
            onDetected?()
        }
    }

    var onDetected: (() -> Void)?
    var onSonyOrEmptyScan: (() -> Void)? {
        get { sony.onFirstScan }
        set { sony.onFirstScan = newValue }
    }
    var isFuji: Bool { source == .fuji }
    var demo: Bool { isFuji ? tether.demo : sony.demo }
    var busy: Bool { switching || tether.applying || tether.phase == .closing }
    var props: [UInt16: SonyProp] { isFuji ? [:] : sony.props }
    var connecting: Bool { if case .connecting = link { return true }; return false }
    var isReady: Bool { if case .ready = link { return true }; return false }
    var link: Link {
        if switching { return .connecting(source.rawValue) }
        if !isFuji { return sony.link }
        switch tether.phase {
        case .idle: return tether.problem.map(Link.problem) ?? .searching
        case .ready: return .ready(demo ? "X-S20 demo" : source.rawValue)
        case .closing: return .connecting("USB")
        case .connecting: return .connecting(source.rawValue)
        }
    }

    var recording: Bool { isFuji ? tether.recordingSince != nil : sony.recording }
    var recordingSince: Date? { isFuji ? tether.recordingSince : sony.recordingSince }
    var canRecord: Bool { isReady && (!isFuji || tether.canRecord) }
    var battery: Int? {
        if !isFuji { return sony.battery }
        return row("battery").flatMap { Int($0.value.dropLast()) }
    }
    var minutesLeft: Int? {
        if !isFuji { return sony.minutesLeft }
        guard let raw = row("remaining")?.value else { return nil }
        let parts = raw.split(separator: ":").compactMap { Int($0) }
        return parts.count == 3 ? parts[0] * 60 + parts[1] : nil
    }
    var wantsLiveView = true {
        didSet {
            if isFuji { tether.requestPreview(wantsLiveView) }
            else { sony.wantsLiveView = wantsLiveView }
        }
    }

    func row(_ id: String) -> CameraReadout? { tether.values.first { $0.id == id } }
    var settings: [CameraReadout] {
        if isFuji { return tether.values.filter { $0.id != "battery" && $0.id != "remaining" } }
        return Setting.allCases.map { .init(id: $0.rawValue, title: $0.title, value: value($0), choices: options($0)) }
    }

    func value(_ setting: Setting) -> String {
        isFuji ? row(setting.tetherID)?.value ?? "—" : sony.value(setting)
    }

    func options(_ setting: Setting) -> [String] {
        if !isFuji { return sony.options(setting) }
        return recording ? [] : row(setting.tetherID)?.choices ?? []
    }

    func set(_ field: CameraReadout, to target: String) async throws -> String {
        guard !busy, !recording, isReady, settings.contains(field), field.choices.contains(target) else {
            throw CameraError("The setting changed or is unavailable. Choose again.")
        }
        if isFuji { return try await tether.set(field, to: target) }
        guard let key = Setting(rawValue: field.id) else { throw CameraError("Unknown camera setting.") }
        return try await sony.set(key, to: target)
    }

    @discardableResult func set(_ s: Setting, to wanted: String) async throws -> String {
        guard !switching else { throw CameraError("Wait for the camera to connect.") }
        if !isFuji { return try await sony.set(s, to: wanted) }
        guard let field = row(s.tetherID) else { throw CameraError("This camera does not support \(s.title).") }
        guard let target = compatible(wanted, with: field) else {
            throw CameraError("\(field.title) \(wanted) is unavailable on the X-S20.")
        }
        if target == field.value { return target }
        return try await set(field, to: target)
    }

    /// Normalize units in existing recipes. Never round to an unrequested choice.
    func compatible(_ wanted: String, with field: CameraReadout) -> String? {
        func canonical(_ text: String) -> String {
            switch field.id {
            case "shutter": return text.replacingOccurrences(of: " s", with: "")
            case "kelvin": return text.replacingOccurrences(of: " K", with: "K")
            default: return text
            }
        }
        return field.choices.first { canonical($0) == canonical(wanted) }
    }

    func select(_ next: CameraSource, demo: Bool = false, connect: Bool = true) async {
        guard !busy, !recording else { return }
        autoDetect = false
        switching = true
        if isFuji { await tether.shutdown() } else { sony.suspend() }
        frames.clear()
        source = next
        frames.colour = isFuji ? .fuji : .sony
        wantsLiveView = true
        switching = false
        guard connect else { return }
        if demo || simulatedOnly { startDemo() } else { start() }
    }

    func start() {
        guard !switching else { return }
        if simulatedOnly { startDemo(); return }
        if isFuji { tether.connect(.xS20, demo: false, preview: wantsLiveView) }
        else { sony.start() }
    }

    func startDemo() {
        if isFuji { tether.connect(.xS20, demo: true, preview: wantsLiveView) }
        else { sony.startDemo() }
    }

    func reconnect() {
        guard !busy, !recording, !simulatedOnly else { return }
        if isFuji || link == .searching { start() } else { sony.reconnect() }
    }

    func disconnect() {
        guard !busy, !recording else { return }
        autoDetect = false
        if isFuji { tether.disconnect() } else { sony.suspend() }
        if wantsLiveView { frames.clear() }
    }

    func shutdown() {
        if isFuji { tether.disconnect() } else { sony.shutdown() }
    }

    func finish() async {
        // macOS can invalidate the open PTP session when either device
        // browser stops. Drain preview and close its session first.
        await tether.shutdown()
        sony.shutdown()
    }

    func startRecording() async throws {
        guard canRecord, !busy else { throw CameraError("Camera recording is unavailable. Check the camera.") }
        if isFuji { try await tether.record(true) } else { try await sony.startRecording() }
    }
    func stopRecording() async throws {
        if isFuji {
            if recording { try await tether.record(false) }
        } else { try await sony.stopRecording() }
    }
}
