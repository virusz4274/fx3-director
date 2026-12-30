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

/// Group very long temperature menus without losing the actual 10 K increments.
struct CameraControl: View {
    let field: CameraReadout
    let change: (String) -> Void

    @ViewBuilder private func choices(_ options: [String]) -> some View {
        ForEach(options, id: \.self) { option in
            Button { change(option) } label: {
                if option == field.value { Label(option, systemImage: "checkmark") }
                else { Text(option) }
            }.disabled(option == field.value)
        }
    }

    var body: some View {
        Menu {
            if field.choices.count > 80 {
                ForEach(Array(stride(from: 0, to: field.choices.count, by: 50)), id: \.self) { start in
                    let options = Array(field.choices.dropFirst(start).prefix(50))
                    Menu("\(options.first ?? "") – \(options.last ?? "")") { choices(options) }
                }
            } else { choices(field.choices) }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 3) {
                    Text(field.title).lineLimit(1).minimumScaleFactor(0.8)
                    if !field.choices.isEmpty { Image(systemName: "chevron.down").font(.system(size: 8)) }
                }.font(.caption).foregroundStyle(.secondary)
                Text(field.value).font(.system(size: 15, weight: .medium)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .disabled(field.choices.isEmpty)
        .help("\(field.title) · \(field.value)" + (field.choices.isEmpty ? " · Read only" : ""))
    }
}

struct CameraConnection: View {
    @ObservedObject var camera: Camera
    @ObservedObject var director: Director
    @ObservedObject var hdmi: HDMI

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connect your \(camera.source.rawValue)").font(.title2).bold()
            if case .problem(let text) = camera.link { Text(text).foregroundStyle(.orange) }
            if let model = camera.source.model {
                Text(model.setup).lineSpacing(4)
                Text("Close other tethering apps. Allow removable volume access if macOS asks.").foregroundStyle(.secondary)
            } else {
                Text("Choose USB Remote Shooting (PC Remote) on the FX3 and connect a USB-C data cable. Close Imaging Edge and Photos.").lineSpacing(4)
            }
            if let e = hdmi.error { Text(e).foregroundStyle(.orange) }
            HStack {
                Button(camera.usesTether ? "Connect in standby" : "Connect") { camera.reconnect() }
                    .buttonStyle(.borderedProminent)
                if camera.supportsDemo {
                    Button("Try demo") { camera.startDemo() }.disabled(camera.recordingUnknown)
                }
                ForEach(CameraSource.allCases.filter { $0 != camera.source }, id: \.id) { candidate in
                    Button("Use " + candidate.rawValue) {
                        director.select(candidate, hdmi: hdmi, connect: false)
                    }.disabled(camera.recordingUnknown)
                }
            }.disabled(camera.busy || camera.connecting || director.busy != nil || director.isRecording)
        }.frame(maxWidth: 450, alignment: .leading).padding(24)
            .background(.background, in: RoundedRectangle(cornerRadius: 12))
    }
}
