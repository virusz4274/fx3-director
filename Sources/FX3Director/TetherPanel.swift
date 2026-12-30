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
                .preferredColorScheme(.dark)
        }
        .defaultSize(width: 480, height: 480)
    }
}

struct CameraSettingLabel: View {
    let field: CameraReadout
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(field.title).font(.caption).foregroundStyle(.secondary)
            Text(field.value).font(.system(size: 15, weight: .medium)).monospacedDigit().lineLimit(1)
        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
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
                connection
            }
            Divider()
            if let problem = controller.problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if controller.phase == .ready {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 116), spacing: 16)], alignment: .leading, spacing: 18) {
                    ForEach(controller.values) { field in
                        if field.choices.isEmpty {
                            CameraSettingLabel(field: field)
                        } else {
                            Menu {
                                ForEach(field.choices, id: \.self) { choice in
                                    Button(choice) { controller.propose(field, to: choice) }
                                        .disabled(choice == field.value)
                                }
                            } label: { CameraSettingLabel(field: field) }
                            .menuStyle(.button).disabled(controller.applying)
                        }
                    }
                }
                if let edit = controller.proposal {
                    HStack {
                        Text("\(edit.field.title)  \(edit.field.value) → \(edit.target)").monospacedDigit()
                        Spacer()
                        Button("Cancel") { controller.cancelEdit() }
                        Button("Apply in standby") { controller.confirmStandby() }
                            .buttonStyle(.borderedProminent)
                    }
                    Text("Confirm the camera is in movie standby before applying.").font(.caption)
                } else if controller.applying {
                    Text("Checking the new value…")
                }
            } else {
                Text(model.setup).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Divider()
            Label("Check recording on the camera. This window can’t tell when recording starts or stops.",
                  systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20).frame(minWidth: 440, minHeight: 430)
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
