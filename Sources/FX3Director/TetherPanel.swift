import StudioCore
import SwiftUI

/// The studio owns the only camera session, including when launched with --fujifilm.
@MainActor final class TetherLifecycle: NSObject, NSApplicationDelegate {
    weak var camera: Camera?
    weak var director: Director?
    weak var prompter: PrompterSession?

    struct TakeHistoryQuitRisk: Equatable {
        let revision: UUID
        let status: ShotHistoryStore.UnsavedStatus
    }

    struct PrompterSettingsQuitRisk: Equatable {
        let revision: UUID
        let status: PrompterSession.SettingsSaveStatus
    }

    struct QuitApprovals {
        var takeHistory: TakeHistoryQuitRisk?
        var prompterSettings: PrompterSettingsQuitRisk?
    }

    func takeHistoryQuitRisk() -> TakeHistoryQuitRisk? {
        guard let history = director?.historyStore, let status = history.unsavedStatus else { return nil }
        return TakeHistoryQuitRisk(revision: history.writeRevision, status: status)
    }

    func prompterSettingsQuitRisk() -> PrompterSettingsQuitRisk? {
        guard let prompter, let status = prompter.settingsSaveStatus else { return nil }
        return PrompterSettingsQuitRisk(revision: prompter.settingsWriteRevision, status: status)
    }

    /// The test seam exercises the decision without opening a modal window.
    /// A real quit always requires an explicit override when logs are unsaved.
    func mayQuitWithUnsavedTakeHistory(approved: TakeHistoryQuitRisk? = nil,
                                      confirm: ((ShotHistoryStore.UnsavedStatus) -> Bool)? = nil) -> Bool {
        guard let risk = takeHistoryQuitRisk(), risk != approved else { return true }
        let status = risk.status
        if let confirm { return confirm(status) }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = status.quitTitle
        alert.informativeText = status.quitExplanation
        let keepOpen = alert.addButton(withTitle: "Keep open")
        let quit = alert.addButton(withTitle: "Quit anyway")
        keepOpen.keyEquivalent = "\r"
        quit.keyEquivalent = ""
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// The worker or another event may change the risk while the modal alert
    /// runs. Reconfirm that new state rather than treating it as pre-approved.
    func confirmCurrentTakeHistoryRisk(startingWith previous: TakeHistoryQuitRisk? = nil,
                                       confirm: ((ShotHistoryStore.UnsavedStatus) -> Bool)? = nil)
        -> (allowed: Bool, approved: TakeHistoryQuitRisk?) {
        var approved = previous
        while let risk = takeHistoryQuitRisk() {
            if risk == approved { return (true, risk) }
            guard mayQuitWithUnsavedTakeHistory(approved: approved, confirm: confirm) else {
                return (false, approved)
            }
            approved = risk
        }
        return (true, nil)
    }

    func mayQuitWithUnsavedPrompterSettings(approved: PrompterSettingsQuitRisk? = nil,
                                           confirm: ((PrompterSession.SettingsSaveStatus) -> Bool)? = nil) -> Bool {
        guard let risk = prompterSettingsQuitRisk(), risk != approved else { return true }
        let status = risk.status
        if let confirm { return confirm(status) }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = status.quitTitle
        alert.informativeText = status.quitExplanation
        let keepOpen = alert.addButton(withTitle: "Keep open")
        let quit = alert.addButton(withTitle: "Quit anyway")
        keepOpen.keyEquivalent = "\r"
        quit.keyEquivalent = ""
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// A modal can process callbacks or edits for either store. An override
    /// approves only the exact revision and status shown, so recheck both
    /// risks after every alert and again after the camera has shut down.
    func confirmCurrentUnsavedRisks(startingWith previous: QuitApprovals = .init(),
                                    confirmTakeHistory: ((ShotHistoryStore.UnsavedStatus) -> Bool)? = nil,
                                    confirmPrompterSettings: ((PrompterSession.SettingsSaveStatus) -> Bool)? = nil)
        -> (allowed: Bool, approved: QuitApprovals) {
        var approved = previous
        while true {
            if let risk = takeHistoryQuitRisk() {
                if risk != approved.takeHistory {
                    guard mayQuitWithUnsavedTakeHistory(approved: approved.takeHistory, confirm: confirmTakeHistory) else {
                        return (false, approved)
                    }
                    approved.takeHistory = risk
                    continue
                }
            } else { approved.takeHistory = nil }

            if let risk = prompterSettingsQuitRisk() {
                if risk != approved.prompterSettings {
                    guard mayQuitWithUnsavedPrompterSettings(approved: approved.prompterSettings,
                                                            confirm: confirmPrompterSettings) else {
                        return (false, approved)
                    }
                    approved.prompterSettings = risk
                    continue
                }
            } else { approved.prompterSettings = nil }
            return (true, approved)
        }
    }

    private func cameraAllowsQuit() -> Bool {
        guard let camera else { return true }
        guard !camera.recording && !(camera.busy && camera.tether.phase != .closing) else {
            let alert = NSAlert()
            alert.messageText = "Check recording before quitting"
            alert.informativeText = "A camera recording or command is active. Stop the take before quitting FX3 Director."
            alert.runModal()
            return false
        }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard cameraAllowsQuit() else { return .terminateCancel }
        let decision = confirmCurrentUnsavedRisks()
        guard decision.allowed else { return .terminateCancel }
        // A recorder can change while the warning is open; never disconnect a
        // newly active camera just because the previous check succeeded.
        guard cameraAllowsQuit() else { return .terminateCancel }
        guard let camera else { return .terminateNow }
        Task { [weak self] in
            guard self?.cameraAllowsQuit() ?? true else {
                sender.reply(toApplicationShouldTerminate: false)
                return
            }
            await camera.finish()
            // Shutdown can itself deliver a new observation or failure. A
            // prior override does not approve that changed risk implicitly.
            let allowed = (self?.confirmCurrentUnsavedRisks(startingWith: decision.approved).allowed ?? true)
                && (self?.cameraAllowsQuit() ?? true)
            sender.reply(toApplicationShouldTerminate: allowed)
        }
        return .terminateLater
    }
}

/// The strip is a useful subset. Studio always lists every reported field,
/// including read-only values and any added by another camera provider.
struct ExposureStrip: View {
    @ObservedObject var camera: Camera
    @ObservedObject var director: Director
    @ObservedObject var obs: OBS
    @ObservedObject var ui: UIState

    static func fields(_ settings: [CameraReadout], compact: Bool) -> [CameraReadout] {
        let white = settings.first { $0.key == "whiteBalance" }
        let showTemperature = white?.value == "Kelvin" && settings.contains { $0.key == "kelvin" }
        let balance = showTemperature ? "kelvin" : "whiteBalance"
        let keys = compact ? ["aperture", "shutter", "iso", balance, "focus"]
                           : ["program", "aperture", "shutter", "iso", "compensation", balance, "focus"]
        let rows = keys.compactMap { key in settings.first { $0.key == key } }
        return rows.isEmpty ? Array(settings.prefix(keys.count)) : rows
    }

    /// Share one strip position while keeping each camera field and its own choices intact.
    static func balanceMode(for field: CameraReadout, in settings: [CameraReadout]) -> CameraReadout? {
        guard field.key == "kelvin" else { return nil }
        return settings.first { $0.key == "whiteBalance" && $0.value == "Kelvin" }
    }

    var body: some View {
        GeometryReader { size in
            let compact = size.size.width < 740
            let settings = camera.settings
            HStack(spacing: 10) {
                ForEach(Self.fields(settings, compact: compact)) { field in
                    CameraControl(field: field, director: director, inline: false,
                                  balanceMode: Self.balanceMode(for: field, in: settings))
                }
                // Keep the same column widths when switching inspector sections.
                let showing = ui.isShowing(.studio)
                Toggle(isOn: Binding(get: { showing }, set: { show in
                    if show { ui.show(.studio) } else { ui.inspector = false }
                })) {
                    Label("Camera settings", systemImage: "slider.horizontal.3")
                }
                .toggleStyle(.button).labelStyle(.iconOnly).controlSize(.large).fixedSize()
                .help(showing ? "Hide the Studio inspector" : "Show all camera settings")
            }
            .padding(.horizontal, 16)
            .frame(height: size.size.height)
        }
        .frame(height: 64)
        .background(.background)
    }
}

struct CameraControl: View {
    let field: CameraReadout
    let director: Director
    let inline: Bool
    var balanceMode: CameraReadout? = nil
    private let locked: Bool

    init(field: CameraReadout, director: Director, inline: Bool, balanceMode: CameraReadout? = nil) {
        self.field = field
        self.director = director
        self.inline = inline
        self.balanceMode = balanceMode
        // A recorder transition can lock a menu without changing its reading.
        locked = director.editsLocked || director.busy != nil
    }

    var editable: Bool { !field.choices.isEmpty || balanceMode?.choices.isEmpty == false }
    var canAdjust: Bool { editable && !locked }

    var guidance: String {
        if director.uncertain { return "Check recorder status before changing settings." }
        if director.isRecording { return "Settings are locked during recording or streaming." }
        if director.editsLocked || director.busy != nil { return "Wait for the current task to finish." }
        if editable {
            if let balanceMode {
                if field.choices.isEmpty { return "Temperature is read only. Choose a white balance mode." }
                if balanceMode.choices.isEmpty { return "Only the temperature can be adjusted in this mode." }
                return "Choose a white balance mode or temperature. Changes apply immediately."
            }
            return "Changes apply immediately."
        }
        if director.camera.source.id == "gphoto" { return "The gPhoto connection only reads settings." }
        if field.key == "kelvin", director.camera.value(.wb) != "Kelvin",
           director.camera.options(.wb).contains("Kelvin") {
            return "Choose Kelvin under White balance to adjust temperature."
        }
        return "The camera offers no editable choices for this setting in its current mode."
    }

    private var title: String {
        if balanceMode != nil || field.key == "whiteBalance" { return "White balance" }
        if inline { return field.title }
        switch field.key {
        case "program": return "Mode"
        case "focus": return "Focus"
        case "compensation": return "Exposure"
        case "kelvin": return "Temperature"
        default: return field.title
        }
    }

    @ViewBuilder private func choices(_ options: [String], for setting: CameraReadout) -> some View {
        ForEach(options, id: \.self) { option in
            Button {
                Task {
                    do {
                        guard !director.editsLocked, director.busy == nil else { throw CameraCommandError.recordingLocked }
                        _ = try await director.camera.set(setting, to: option)
                    } catch { director.say(.problem, error.localizedDescription) }
                }
            } label: {
                if option == setting.value { Label(option, systemImage: "checkmark") }
                else { Text(option) }
            }.disabled(option == setting.value)
        }
    }

    @ViewBuilder private func options(for setting: CameraReadout) -> some View {
        if setting.choices.isEmpty {
            Text("\(setting.value) · Read only").disabled(true)
        } else if setting.choices.count > 80 {
            ForEach(Array(stride(from: 0, to: setting.choices.count, by: 50)), id: \.self) { start in
                let group = Array(setting.choices.dropFirst(start).prefix(50))
                Menu("\(group.first ?? "") – \(group.last ?? "")") { choices(group, for: setting) }
            }
        } else {
            choices(setting.choices, for: setting)
        }
    }

    private var value: some View {
        HStack(spacing: 5) {
            Text(field.value).font(inline ? .body : .system(size: 16, weight: .medium))
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
            if inline || canAdjust {
                Image(systemName: canAdjust ? "chevron.down" : "lock")
                    .font(.caption2.bold()).foregroundStyle(.secondary)
                    .frame(width: 10).accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder private var reading: some View {
        if inline {
            HStack {
                Text(title).foregroundStyle(Color.primary.opacity(0.76))
                Spacer()
                value
            }.frame(minHeight: 25).contentShape(Rectangle())
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.callout).lineLimit(1).minimumScaleFactor(0.85).foregroundStyle(Color.primary.opacity(0.8))
                value
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
    }

    var body: some View {
        Group {
            if !canAdjust {
                reading.accessibilityElement(children: .combine)
            } else {
                Menu {
                    if let balanceMode {
                        Section("White balance") { options(for: balanceMode) }
                        Section("Temperature") { options(for: field) }
                    } else { options(for: field) }
                } label: { reading.accessibilityElement(children: .ignore) }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .accessibilityLabel(title).accessibilityValue(field.value)
            }
        }
        .accessibilityHint(guidance)
        .help("\(title) · \(field.value) — \(guidance)")
    }
}

extension Director {
    /// A reconnect may be needed to check an unknown camera tally. It must
    /// never switch the monitor input or run during another recorder command.
    var canConnectCamera: Bool {
        !camera.simulatedOnly && !camera.demo && !camera.isReady && !camera.connecting && !camera.busy &&
        !camera.showPhoneConnection && busy == nil && countdown == nil && !isRecording &&
        !recorderBusy && !obs.commandInFlight && !obs.recordingUnknown
    }

    func connectCamera(_ expectedSource: CameraSource) {
        guard canConnectCamera, camera.source == expectedSource else { return }
        camera.reconnect()
    }
}

struct ConnectCameraButton: View {
    @ObservedObject var director: Director
    @ObservedObject var camera: Camera
    @ObservedObject var obs: OBS

    init(_ director: Director) {
        self.director = director
        camera = director.camera
        obs = director.obs
    }

    var body: some View {
        let source = camera.source
        Button(camera.retryPhone == nil ? camera.connectTitle : "Reconnect") {
            director.connectCamera(source)
        }
        .buttonStyle(.borderedProminent)
        .disabled(!director.canConnectCamera)
    }
}

struct CameraConnection: View {
    @ObservedObject var camera: Camera
    @ObservedObject var director: Director
    @ObservedObject var hdmi: HDMI

    var body: some View {
        ViewThatFits(in: .vertical) {
            setup(compact: false).fixedSize(horizontal: false, vertical: true)
            ScrollView { setup(compact: true) }
        }
        .frame(maxWidth: 470)
    }

    private func setup(compact: Bool) -> some View {
        VStack(spacing: compact ? 8 : 14) {
            if camera.connecting {
                ProgressView()
                Text("Connecting to \(camera.source.rawValue)…").font(.title2.bold())
            } else {
                if !compact {
                    Text("Choose your camera").font(.title2.bold())
                }
                cameraChoice
                if compact {
                    // Keep the device and action above the scrollable instructions
                    // even when the teleprompter occupies the top of the preview.
                    if let phone = camera.retryPhone {
                        Text(verbatim: phone.label).font(.headline).monospacedDigit().lineLimit(1).truncationMode(.middle)
                    }
                    if camera.isPhone && camera.recordingUnknown {
                        Text("Check recording on the phone before reconnecting.").foregroundStyle(.orange)
                    }
                    actions.controlSize(.regular)
                }
                if let error = camera.phoneError { Text(error).foregroundStyle(.orange) }
                if case .problem(let text) = camera.link { Text(text).foregroundStyle(.orange) }
                if let phone = camera.retryPhone {
                    if !compact { Text(verbatim: phone.label).font(.headline).monospacedDigit() }
                    if !compact || !camera.recordingUnknown {
                        Text(camera.recordingUnknown
                            ? "Check recording on this phone first. Reconnect to refresh its status."
                            : "Open Blackmagic Camera on the same trusted Wi-Fi network.")
                    }
                } else if camera.isFuji {
                    Text("Turn the dial to the movie icon and open **Network/USB Setting** on the X-S20.")
                    VStack(spacing: 4) {
                        Text("Connection Mode → **USB Tether Shooting Auto**")
                        Text("USB Power Supply/Comm Setting → **Auto**")
                    }
                    Text("With the camera off, connect a USB data cable. Turn it on and close the menus. Leave recording stopped (standby).")
                    Text("Requires firmware 3.30. Close other camera control apps. Allow removable volume access if macOS asks.")
                        .font(.callout).foregroundStyle(.secondary)
                } else if let model = camera.source.model {
                    Text(model.setup)
                    if !camera.isPhone {
                        Text("Close other tethering apps. Allow removable volume access if macOS asks.").foregroundStyle(.secondary)
                    }
                } else {
                    Text("Choose USB Remote Shooting (PC Remote) on the FX3 and connect a USB-C data cable. Close Imaging Edge and Photos.")
                }
                if !compact { actions.controlSize(.large) }
            }
        }
        .multilineTextAlignment(.center).lineSpacing(3).padding(compact ? 8 : 20)
        .disabled(camera.busy || director.busy != nil || director.isRecording)
    }

    private var cameraChoice: some View {
        let sources = CameraSource.allCases.filter { !camera.simulatedOnly || $0.supportsDemo }
        let picker = Picker("Camera", selection: Binding(get: { camera.source }, set: { source in
            guard source != camera.source, hdmi.activeID == nil, !camera.connecting, !camera.isReady else { return }
            director.select(source, hdmi: hdmi, connect: false)
        })) {
            ForEach(sources) { source in
                Text(source.rawValue).tag(source)
            }
        }
        return ViewThatFits(in: .horizontal) {
            picker.labelsHidden().pickerStyle(.segmented).fixedSize()
            picker.pickerStyle(.menu)
        }
        .disabled(director.editsLocked)
    }

    private var actions: some View {
        HStack {
            if !camera.simulatedOnly {
                ConnectCameraButton(director)
                if camera.retryPhone != nil {
                    Button(camera.recordingUnknown ? "Update details…" : "Saved phones…") {
                        camera.choosePhone()
                    }
                }
            }
            if camera.supportsDemo {
                Button("Try demo") { camera.startDemo() }.disabled(director.editsLocked)
            }
        }
    }
}
