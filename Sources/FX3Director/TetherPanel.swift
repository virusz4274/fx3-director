import StudioCore
import SwiftUI

/// The studio owns the only camera session, including when launched with --fujifilm.
@MainActor final class TetherLifecycle: NSObject, NSApplicationDelegate {
    weak var camera: Camera?
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let camera else { return .terminateNow }
        if camera.recording || camera.busy && camera.tether.phase != .closing {
            let alert = NSAlert()
            alert.messageText = "Check recording before quitting"
            alert.informativeText = "A camera recording or command is active. Stop the take before quitting FX3 Director."
            alert.runModal()
            return .terminateCancel
        }
        Task {
            await camera.finish()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

/// The strip is a useful subset. Studio always lists every reported field,
/// including read-only values and any added by another camera provider.
struct ExposureStrip: View {
    @ObservedObject var camera: Camera
    @ObservedObject var director: Director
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
                if !ui.inspector || ui.section != .studio {
                    Button { ui.show(.studio) } label: {
                        Label("All camera settings", systemImage: "slider.horizontal.3").labelStyle(.iconOnly)
                    }.help("Show all camera settings")
                }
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

    var editable: Bool { !field.choices.isEmpty || balanceMode?.choices.isEmpty == false }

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
        if inline { return field.title }
        if balanceMode != nil { return "White balance" }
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
            if editable {
                Image(systemName: "chevron.down").font(.caption2.bold()).foregroundStyle(.secondary)
            } else if inline {
                Image(systemName: "lock").font(.caption2).foregroundStyle(.secondary)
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
            if !editable {
                reading.accessibilityElement(children: .combine)
            } else {
                Menu {
                    if let balanceMode {
                        Section("White balance") { options(for: balanceMode) }
                        Section("Temperature") { options(for: field) }
                    } else { options(for: field) }
                } label: { reading.accessibilityElement(children: .ignore) }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .disabled(director.editsLocked || director.busy != nil)
                .accessibilityLabel(title).accessibilityValue(field.value)
            }
        }
        .accessibilityHint(guidance)
        .help("\(title) · \(field.value) — \(guidance)")
    }
}

struct CameraConnection: View {
    @ObservedObject var camera: Camera
    @ObservedObject var director: Director
    @ObservedObject var hdmi: HDMI

    var body: some View {
        ViewThatFits(in: .vertical) {
            setup.fixedSize(horizontal: false, vertical: true)
            ScrollView { setup }
        }
        .frame(maxWidth: 470)
    }

    private var setup: some View {
        VStack(spacing: 14) {
            if camera.connecting {
                ProgressView()
                Text("Connecting to \(camera.source.rawValue)…").font(.title2.bold())
            } else {
                Image(systemName: "camera").font(.system(size: 36)).foregroundStyle(.secondary)
                Text("Connect your \(camera.source.rawValue)").font(.title2.bold())
                if case .problem(let text) = camera.link { Text(text).foregroundStyle(.orange) }
                if let model = camera.source.model {
                    Text(model.setup)
                    Text("Close other tethering apps. Allow removable volume access if macOS asks.").foregroundStyle(.secondary)
                } else {
                    Text("Choose USB Remote Shooting (PC Remote) on the FX3 and connect a USB-C data cable. Close Imaging Edge and Photos.")
                }
                HStack {
                    if !camera.simulatedOnly {
                        Button(camera.recordingUnknown ? "Reconnect to check status" : camera.usesTether ? "Connect in standby" : "Connect") {
                            camera.reconnect()
                        }.buttonStyle(.borderedProminent)
                    }
                    if camera.supportsDemo {
                        Button("Try demo") { camera.startDemo() }.disabled(director.editsLocked)
                    }
                }.controlSize(.large)
                Menu("Choose another camera") {
                    ForEach(CameraSource.allCases.filter { $0 != camera.source }) { candidate in
                        Button(candidate.rawValue) {
                            director.select(candidate, hdmi: hdmi, connect: false)
                        }.disabled(camera.simulatedOnly && !candidate.supportsDemo)
                    }
                }.fixedSize().disabled(director.editsLocked)
            }
        }
        .multilineTextAlignment(.center).lineSpacing(3).padding(20)
        .disabled(camera.busy || director.busy != nil || director.isRecording)
    }
}
