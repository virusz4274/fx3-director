import Foundation
import Combine
import StudioCore

/// Compatibility facade. All writes, including menu actions, go through the
/// same capability validation before the driver checks the live hardware.
@MainActor final class Camera: ObservableObject, CameraWriter {
    @Published private(set) var source = CameraSource.sony
    @Published private(set) var switching = false
    @Published private var writing = false
    private let sony: SonyCamera
    let tether = TetherController()
    @Published var showPhoneConnection = false
    @Published var phoneError: String?
    let phones: BlackmagicPhones
    let frames: FrameStore
    private var observers = Set<AnyCancellable>()
    private var autoDetect = true
    let simulatedOnly: Bool
    private var driver: any StudioCameraAdapter { usesTether ? tether : sony }
    private var priorControls: [CameraReadout] = []
    private var revision: UInt64 = 0
    private var lastSession: UUID?
    private var generation: UInt64 = 0

    init(frames: FrameStore, simulatedOnly: Bool = false, phones: BlackmagicPhones? = nil) {
        self.frames = frames
        self.simulatedOnly = simulatedOnly
        self.phones = simulatedOnly ? BlackmagicPhones() : phones ?? BlackmagicPhones()
        sony = SonyCamera(frames: frames)
        self.phones.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &observers)
        sony.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &observers)
        tether.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &observers)
        tether.frames.onChange = { [weak self] frame in
            guard let self, usesTether, wantsLiveView else { return }
            if let frame {
                let source: FrameStore.Source = isPhone ? .phone(sessionID) : .usb(sessionID)
                frames.push(frame, source: source, captured: tether.frames.stamp)
            } else { frames.clear() }
        }
        sony.onFuji = { [weak self] in
            guard let self, autoDetect, !switching, !usesTether, !sony.demo, !sony.isReady, wantsLiveView else { return }
            onDetected?()
        }
    }

    var onDetected: (() -> Void)?
    var onSonyOrEmptyScan: (() -> Void)? {
        get { sony.onFirstScan }
        set { sony.onFirstScan = newValue }
    }
    var isPhone: Bool { source == .blackmagic }
    var previewTransport: String { isPhone ? "Wi-Fi" : "USB" }
    var connectTitle: String {
        if isPhone, let phone = retryPhone {
            let name = phone.title.count > 22 ? String(phone.title.prefix(21)) + "…" : phone.title
            let needsAddress = name != phone.title || savedPhones.contains { $0.id != phone.id && $0.title == name }
            return "Reconnect \(name)" + (needsAddress ? " · \(phone.addressLabel)" : "")
        }
        if let retry = phoneRetryForm {
            return retry.host.isEmpty ? "Update phone details…" : "Retry \(retry.host)…"
        }
        if recordingUnknown { return "Reconnect to check status" }
        if isPhone { return "Connect phone…" }
        return usesTether ? "Connect in standby" : "Connect"
    }
    var isFuji: Bool { source == .fuji }
    var usesTether: Bool { source.model != nil }
    var prefersOBS: Bool { source.prefersOBS }
    var kelvinHint: String? { usesTether || !isReady ? nil : "any 100K step from 2500K to 9900K (select Kelvin white balance first)" }
    var pausesPreviewForTake: Bool { source.model?.pausesPreviewForTake == true }
    var supportsDemo: Bool { source.supportsDemo }
    var supportsPreview: Bool { driver.supportsPreview }
    var sessionID: UUID { driver.sessionID }
    /// Only persist identities supplied by the driver, never a session UUID.
    var stableIdentity: String? {
        guard isReady, let identity = driver.localIdentity, !identity.isEmpty else { return nil }
        return identity
    }
    var demo: Bool { driver.demo }
    var busy: Bool { switching || writing || driver.busy }
    var controlsLocked: Bool { busy || recording || recordingUnknown }
    var props: [UInt16: SonyProp] { usesTether ? [:] : sony.props }
    var connecting: Bool { if case .connecting = link { return true }; return false }
    var isReady: Bool { if case .ready = link { return true }; return false }
    var link: Link { switching ? .connecting(source.rawValue) : driver.link }
    var recording: Bool { recordingSince != nil }
    var recordingUnknown: Bool { driver.recordingUnknown }
    var recordingSince: Date? { driver.recordingSince }
    var canRecord: Bool { isReady && driver.canRecord && !recordingUnknown }
    var battery: Int? { driver.battery }
    var minutesLeft: Int? { driver.minutesLeft }
    var wantsLiveView = true {
        didSet { driver.requestPreview(wantsLiveView) }
    }

    var settings: [CameraReadout] {
        guard isReady else { return [] }
        return driver.controlRows.map { value in
            var field = value
            field.session = sessionID
            if recording || recordingUnknown { field.choices = [] }
            return field
        }
    }

    var settingRevision: UInt64 {
        let current = settings
        if sessionID != lastSession {
            lastSession = sessionID
            generation &+= 1
        }
        if current != priorControls {
            priorControls = current
            revision &+= 1
        }
        return revision
    }

    var cameraSnapshot: CameraSnapshot {
        let version = settingRevision
        let device = DeviceID(driver.localIdentity ?? sessionID.uuidString)
        let session = SessionID(device: device, generation: generation)
        return CameraSnapshot(session: session, revision: version, fields: priorControls.map(\.descriptor),
                              locked: !isReady || controlsLocked)
    }

    func row(_ id: String) -> CameraReadout? {
        if id == "battery" || id == "remaining" { return tether.values.first { $0.id == id } }
        return settings.first { $0.id == id }
    }
    private func field(_ setting: Setting) -> CameraReadout? {
        row(usesTether ? setting.tetherID : setting.rawValue)
    }
    func value(_ setting: Setting) -> String { field(setting)?.value ?? "—" }
    func options(_ setting: Setting) -> [String] { field(setting)?.choices ?? [] }

    @discardableResult func apply(_ edit: CameraEdit) async throws -> CameraOption {
        try await apply(edit, onSend: nil)
    }

    private func apply(_ edit: CameraEdit, onSend: CameraWriteCheck?) async throws -> CameraOption {
        try Task.checkCancellation()
        try cameraSnapshot.validate(edit)
        guard let field = driver.controlRows.first(where: { $0.key == edit.key }) else {
            throw CameraCommandError.stale
        }
        let active = sessionID
        writing = true
        defer { writing = false }
        let observed = try await driver.write(field, to: edit.target.token, onSend: onSend)
        guard active == sessionID, isReady else { throw CameraCommandError.stale }
        guard observed == edit.target.token,
              driver.controlRows.first(where: { $0.key == edit.key })?.value == observed
        else { throw CameraCommandError.unconfirmed }
        return edit.target
    }

    func set(_ field: CameraReadout, to target: String, onSend: CameraWriteCheck? = nil) async throws -> String {
        guard !controlsLocked, isReady, settings.contains(field), field.choices.contains(target),
              let option = field.option(target) else {
            throw CameraError("The setting changed or is unavailable. Choose again.")
        }
        let edit = try cameraSnapshot.request(key: field.key, value: option.value)
        return try await apply(edit, onSend: onSend).token
    }

    func exactTarget(_ setting: Setting, value: String) -> String? {
        guard !controlsLocked, var current = field(setting) else { return nil }
        if !usesTether, setting == .kelvin, self.value(.wb) != "Kelvin", options(.wb).contains("Kelvin"),
           let descriptor = sony.props[setting.code] {
            current.choices = descriptor.options.map(setting.label)
        }
        return compatible(value, with: current)
    }

    @discardableResult func setExact(_ setting: Setting, to wanted: String,
                                     onSend: CameraWriteCheck? = nil,
                                     beforeWrite: @MainActor () throws -> Void = {}) async throws -> String {
        if !usesTether, setting == .kelvin, value(.wb) == "Kelvin" {
            // On the FX3 the white-balance change can be visible one property
            // poll before the temperature descriptor becomes writable.
            let active = sessionID
            for _ in 0..<10 where options(.kelvin).isEmpty {
                try await Task.sleep(for: .milliseconds(150))
                guard active == sessionID, isReady, !controlsLocked, value(.wb) == "Kelvin"
                else { throw CameraCommandError.stale }
            }
        }
        guard let current = field(setting), let target = exactTarget(setting, value: wanted) else {
            throw CameraError("\(setting.title) is locked or unavailable on this camera.")
        }
        if target == current.value { return target }
        // The active profile or AI permission could change during the descriptor wait.
        try beforeWrite()
        return try await set(current, to: target, onSend: onSend)
    }

    /// Compatibility for original Sony recipes that specify temperature without
    /// white balance. Resolve the prerequisite first and refresh its descriptor.
    @discardableResult func set(_ setting: Setting, to wanted: String) async throws -> String {
        if !usesTether, setting == .kelvin, value(.wb) != "Kelvin" {
            guard let property = sony.props[setting.code],
                  property.options.contains(where: { setting.label($0) == wanted.replacingOccurrences(of: " K", with: "K") })
            else { throw CameraError("The requested temperature is unavailable.") }
            try await setExact(.wb, to: "Kelvin")
        }
        return try await setExact(setting, to: wanted)
    }

    func compatible(_ wanted: String, with field: CameraReadout) -> String? {
        func canonical(_ text: String) -> String {
            switch field.id {
            case "shutter": return text.hasSuffix(" s") ? String(text.dropLast(2)) : text
            case "kelvin": return text.replacingOccurrences(of: " K", with: "K")
            default: return text
            }
        }
        let options = field.choices.filter { canonical($0) == canonical(wanted) }
        return options.count == 1 ? options[0] : nil
    }

    func select(_ next: CameraSource, demo: Bool = false, connect: Bool = true) async {
        guard !controlsLocked, !((demo || simulatedOnly) && !next.supportsDemo) else { return }
        autoDetect = false
        switching = true
        await driver.drain()
        frames.clear()
        guard !recordingUnknown, !Task.isCancelled else { switching = false; return }
        showPhoneConnection = false
        phoneError = nil
        source = next
        frames.colour = next.colour
        wantsLiveView = true
        switching = false
        guard connect else { return }
        if demo || simulatedOnly { startDemo() } else { start() }
    }

    /// Passive discovery never sends a command or opens a Sony control session.
    func discover() {
        guard !switching, !simulatedOnly, !usesTether, !demo, !isReady else { return }
        sony.start(open: false)
    }

    func start() {
        guard !switching else { return }
        if simulatedOnly { startDemo(); return }
        if isPhone {
            if let phone = retryPhone { reconnectPhone(phone) }
            else { choosePhone() }
            return
        }
        if let model = source.model { tether.connect(model, demo: false, preview: wantsLiveView) }
        else { sony.start() }
    }

    func startDemo() {
        guard supportsDemo, !controlsLocked else { return }
        if let model = source.model { tether.connect(model, demo: true, preview: wantsLiveView) }
        else { sony.startDemo() }
    }

    func reconnect() {
        guard !busy, !recording, !simulatedOnly else { return }
        if usesTether || link == .searching { start() } else { sony.reconnect() }
    }

    func disconnect() {
        guard !busy, !recording else { return }
        autoDetect = false
        driver.disconnect()
        if wantsLiveView { frames.clear() }
    }

    func shutdown() {
        if usesTether { tether.disconnect() } else { sony.shutdown() }
    }

    func finish() async {
        // macOS can invalidate the open PTP session when either device
        // browser stops. Drain preview and close its session first.
        await tether.shutdown()
        await sony.drain()
        sony.shutdown()
        frames.clear()
    }

    func startRecording() async throws {
        guard canRecord, !controlsLocked else { throw CameraError("Camera recording is unavailable. Check the camera.") }
        try await driver.beginTake()
    }

    func stopRecording() async throws {
        guard recording else {
            if recordingUnknown { throw CameraError("Check recording on the camera.") }
            return
        }
        guard !busy, canRecord else { throw CameraError("Stop this take on the camera and check the indicator.") }
        try await driver.endTake()
    }
}
