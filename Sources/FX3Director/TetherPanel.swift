import SwiftUI

/// The camera-only launch never creates a Director or an OBS session.
struct TetherApp: App {
    @NSApplicationDelegateAdaptor(TetherLifecycle.self) private var tether
    var body: some Scene { TetherWindow(controller: tether.controller) }
}

@MainActor final class TetherLifecycle: NSObject, NSApplicationDelegate {
    let controller = TetherController()

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard controller.phase != .idle else { return .terminateNow }
        Task {
            await controller.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

struct TetherWindow: Scene {
    let controller: TetherController
    var body: some Scene {
        Window("USB Camera", id: "usb-camera") {
            TetherPanel(controller: controller, model: .xS20)
                .background(Color(nsColor: .windowBackgroundColor))
                .preferredColorScheme(.dark)
        }
        .defaultSize(width: 960, height: 600)
    }
}

struct CameraSettingLabel: View {
    let field: CameraReadout
    var inline = false
    var body: some View {
        if inline {
            HStack {
                Text(field.title).foregroundStyle(.secondary)
                Spacer()
                Text(field.value).monospacedDigit()
            }
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Text(field.title).font(.caption).foregroundStyle(.secondary)
                Text(field.value).font(.system(size: 15, weight: .medium)).monospacedDigit().lineLimit(1)
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
    }
}

@MainActor private struct TetherPanel: View {
    @ObservedObject var controller: TetherController
    let model: TetherModel
    private let demoOnly = CommandLine.arguments.contains("--demo")

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Label(model.name, systemImage: "camera").font(.headline)
                if controller.demo { Text("DEMO").font(.caption.bold()).foregroundStyle(.orange) }
                Spacer()
                if controller.phase == .ready, controller.supportsPreview {
                    Button {
                        controller.togglePreview()
                    } label: {
                        Label(controller.wantsPreview ? "Stop preview" : "Start preview",
                              systemImage: controller.wantsPreview ? "stop.fill" : "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                }
                if controller.phase != .idle { connection }
            }
            Divider()
            if let problem = controller.problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if controller.phase == .ready {
                HStack(spacing: 20) {
                    TetherMonitor(frames: controller.frames, requested: controller.wantsPreview,
                                  available: controller.supportsPreview)
                    settings.frame(width: 242)
                }
            } else {
                VStack(spacing: 16) {
                    Image(systemName: "cable.connector").font(.system(size: 38)).foregroundStyle(.secondary)
                    Text("Connect your " + model.name).font(.title2).bold()
                    Text(model.setup).lineSpacing(4).multilineTextAlignment(.center).frame(maxWidth: 380)
                    if controller.phase == .idle { HStack { connection }.controlSize(.large) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black.opacity(0.3), in: RoundedRectangle(cornerRadius: 10))
            }
            Divider()
            Label("Use movie standby for preview and ISO changes. Check recording on the camera itself.",
                  systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20).frame(minWidth: 800, minHeight: 580)
        .onAppear {
            if demoOnly { controller.connect(model, demo: true) }
            if CommandLine.arguments.contains("--fujifilm") {
                NSApp.setActivationPolicy(.regular)
                NSApp.activate()
                if demoOnly { Tests.snapshotIfAsked() }
            }
        }
        .onDisappear { controller.disconnect() }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Movie settings").font(.headline)
            Divider()
            ForEach(controller.values) { field in
                if !field.choices.isEmpty {
                    Picker(field.title, selection: Binding(get: { field.value },
                        set: { controller.propose(field, to: $0) })) {
                        ForEach(field.choices, id: \.self) { Text($0).tag($0) }
                    }.disabled(controller.applying)
                } else {
                    CameraSettingLabel(field: field, inline: true)
                }
            }
            if let edit = controller.proposal {
                Divider()
                Text("\(edit.field.title)  \(edit.field.value) → \(edit.target)").monospacedDigit().bold()
                Text("Confirm the camera is in movie standby before applying.").font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Cancel") { controller.cancelEdit() }
                    Button("Apply in standby") { controller.confirmStandby() }.buttonStyle(.borderedProminent)
                }
            } else if controller.applying {
                Text("Checking the new value…")
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder private var connection: some View {
        switch controller.phase {
        case .idle:
            Button("Try demo") { controller.connect(model, demo: true) }
            if !demoOnly {
                Button("Connect") { controller.connect(model, demo: false) }.buttonStyle(.borderedProminent)
            }
        case .connecting:
            ProgressView().controlSize(.small)
            Button("Cancel") { controller.disconnect() }
        case .ready:
            Button(controller.demo ? "End demo" : "Disconnect") { controller.disconnect() }
        case .closing:
            Text("Disconnecting…").foregroundStyle(.secondary)
        }
    }
}

private struct TetherMonitor: View {
    @ObservedObject var frames: TetherFrames
    let requested: Bool
    let available: Bool

    var body: some View {
        ZStack {
            Color.black
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                if requested, let frame = frames.image, ContinuousClock.now - frames.stamp < .seconds(2) {
                    Image(decorative: frame, scale: 1).resizable().scaledToFit()
                        .overlay(alignment: .bottomLeading) {
                            Text("\(frame.width) × \(frame.height)" + (frames.fps > 0 ? "   \(frames.fps) fps" : ""))
                                .font(.caption.monospacedDigit()).padding(6)
                                .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 5)).padding(10)
                        }
                } else {
                    Label(!available ? "Preview unavailable" : requested ? "Waiting for a frame…" : "Preview off",
                          systemImage: "video.slash").foregroundStyle(.secondary)
                }
            }
        }.clipShape(RoundedRectangle(cornerRadius: 8))
    }
}
