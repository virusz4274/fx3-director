import SwiftUI

struct MCPIndicator: View {
    @EnvironmentObject private var workspace: MCPWorkspace
    let show: () -> Void

    var body: some View {
        Button(action: show) {
            HStack {
                Label("External assistants (MCP)", systemImage: "point.3.connected.trianglepath.dotted")
                Spacer()
                if workspace.needsAttention { Text("Review").bold() }
                else if workspace.running {
                    Text(workspace.clients.isEmpty ? "Ready" : "\(workspace.clients.count) connected")
                } else { Text("Off").foregroundStyle(.secondary) }
            }.contentShape(Rectangle())
        }.buttonStyle(.link).font(.callout).padding(.top, 3)
    }
}

private final class MCPDialog: ObservableObject {
    @Published var target = MCPSetup.Client.codex
    @Published var action: MCPSetup.Action?
    @Published var working = false
    @Published var message = ""
    @Published var expanded = false
}

struct MCPPanel: View {
    @ObservedObject var workspace: MCPWorkspace
    @ObservedObject var library: SceneLibrary
    let onReview: () -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var dialog = MCPDialog()
    private var setup: MCPSetup { .init(demo: workspace.demo) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("External assistants").font(.title2.bold())
                    Text(workspace.demo ? "MCP  ·  Simulated equipment" : "MCP  ·  This Mac only")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Allow connections", isOn: Binding(get: { workspace.running }, set: {
                    if $0 { workspace.enable() } else { workspace.stop(remember: true) }
                    dialog.message = ""
                })).toggleStyle(.switch).disabled(!workspace.running && (!workspace.modeAllowed || !setup.installed))
            }.padding(20)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("When enabled, any local client using the helper can read studio status, settings and exposure. Your chat may send results to its AI provider. You choose what to share and review changes here.")
                        .foregroundStyle(.secondary)
                    if !workspace.modeAllowed {
                        Label("Leave camera demo to use the studio, or launch the app with --demo for a full rehearsal.", systemImage: "info.circle")
                    } else {
                        if !setup.installed {
                            Label("The StudioMCP helper is missing. Rebuild or reinstall this app.", systemImage: "exclamationmark.triangle")
                        }
                        if let problem = workspace.problem { Text(problem) }
                        if !workspace.clients.isEmpty {
                            HStack {
                                Text("Connections").font(.headline)
                                Spacer()
                                if workspace.clients.count > 1 {
                                    Button("Disconnect all") { workspace.disconnectAll() }
                                }
                            }
                            ForEach(workspace.clients) { client in connection(client) }
                            Text("Clients can reconnect. Turn off Allow connections to stop access.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if !workspace.lastOutcome.isEmpty { Text(workspace.lastOutcome).font(.callout) }
                        if !workspace.clients.isEmpty { Divider() }
                        installation
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
            }
            Divider()
            HStack {
                Button("Test connection") {
                    dialog.working = true
                    Task {
                        let healthy = await setup.check()
                        dialog.message = healthy ? "The local helper reached this app. Ask for studio status in your chat to test the client."
                            : "Couldn’t reach this app. Check that the app and helper are from the same build."
                        dialog.working = false
                    }
                }.disabled(!workspace.running || dialog.working)
                if dialog.working { ProgressView().controlSize(.small) }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(16)
        }
        .frame(width: 570, height: 540)
        .confirmationDialog("\(dialog.action?.rawValue ?? "Edit") \(setup.server) in \(dialog.target.name)?",
                            isPresented: Binding(get: { dialog.action != nil }, set: { if !$0 { dialog.action = nil } }),
                            titleVisibility: .visible, presenting: dialog.action) { selected in
            Button(selected.rawValue, role: selected == .remove ? .destructive : nil) {
                configure(selected, for: dialog.target)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This changes the user-wide MCP entry for all projects. The helper is at \(setup.helper.path). Existing connections close on removal or repair.")
        }
    }

    private var installation: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Set up a client").font(.headline)
            HStack {
                ForEach(MCPSetup.Client.allCases, id: \.self) { client in
                    Button("Add to \(client.name)…") { dialog.target = client; dialog.action = .add }
                        .disabled(!setup.installed)
                }
                Menu("Manage") {
                    ForEach(MCPSetup.Client.allCases, id: \.self) { client in
                        Section(client.name) {
                            Button("Repair…") { dialog.target = client; dialog.action = .repair }
                                .disabled(!setup.installed)
                            Button("Remove…") { dialog.target = client; dialog.action = .remove }
                        }
                    }
                }.fixedSize()
            }.disabled(dialog.working)
            Text("Turn on Allow connections and add your client once. Restart it and ask “What’s connected in my studio?”")
                .font(.callout).foregroundStyle(.secondary)
            if !dialog.message.isEmpty { Text(dialog.message).font(.callout).textSelection(.enabled) }
            DisclosureGroup("Manual setup and other clients", isExpanded: $dialog.expanded) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Use stdio with the server name \(setup.server).")
                    Text(setup.helper.path + (workspace.demo ? "  --demo" : ""))
                        .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    HStack {
                        Button("Copy JSON") { copy(setup.genericConfig) }
                        ForEach(MCPSetup.Client.allCases, id: \.self) { client in
                            Button("Copy \(client.name) command") { copy(setup.command(client)) }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
            }
        }
    }

    private func copy(_ text: String) {
        guard setup.verified else {
            dialog.message = "Couldn’t verify the bundled StudioMCP helper. Rebuild or reinstall this app."
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        dialog.message = "Copied setup for \(setup.server)."
    }

    private func configure(_ selected: MCPSetup.Action, for client: MCPSetup.Client) {
        if selected != .add { workspace.disconnectAll() }
        dialog.working = true
        Task {
            dialog.message = await setup.perform(selected, client: client)
            dialog.working = false
        }
    }

    private func connection(_ client: MCPConnection) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text(client.label).bold()
                    Spacer()
                    Button("Disconnect") { workspace.disconnect(client) }
                }
                if !client.lastRequest.isEmpty {
                    Text("Last request · \(client.lastRequest)").font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Button(client.still == nil ? "Share one still" : "Cancel still sharing") {
                            if client.still == nil { workspace.allowStill(client) }
                            else { client.still = nil; workspace.objectWillChange.send() }
                        }.disabled(client.still == nil && workspace.previewSource == nil)
                    }
                    if !library.scenes.isEmpty {
                        Menu(client.scene.map { "Shared setup · " + $0.recipe.name } ?? "Share a setup") {
                            Button("Stop sharing") { workspace.share(nil, with: client) }
                            if let last = library.lastSetup {
                                Button("Share last setup") { workspace.share(last, with: client) }
                            }
                            Divider()
                            ForEach(library.scenes) { scene in
                                Button(scene.recipe.name) { workspace.share(scene, with: client) }
                            }
                        }
                    }
                }
                if client.still != nil { Text("The next preview request within 30 seconds receives one JPEG.").font(.caption) }
                if client.scene != nil {
                    Text("Only camera and light settings are shared. Names, pictures and notes stay private.").font(.caption)
                }
                if client.pending != nil {
                    Divider()
                    Text("An assistant request is ready to review.").font(.callout)
                    Button("Review assistant request") {
                        // Capture the request before dismissal; the host opens
                        // the nonmodal inspector after the sheet has closed.
                        onReview()
                        dismiss()
                    }
                }
            }.padding(6).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Keep the consequence visible in either review surface without sending
/// details of the existing plan or its history to the assistant.
enum MCPShotPlanReviewCopy {
    static func headline(replacing: Bool) -> String {
        replacing ? "Replace the current shot plan?" : "Load this shot plan?"
    }

    static func action(replacing: Bool) -> String {
        replacing ? "Replace shot plan" : "Load shot plan"
    }

    static func explanation(replacing: Bool) -> String {
        if replacing {
            return ShotChecklistText.replacementWarning
        }
        return "This loads a Director shot plan without starting a recording. Your separate My script draft and existing recordings are unchanged."
    }
}

/// The same review and captured ID can be shown in either the setup panel or
/// the nonmodal inspector. Approval is always revalidated by the workspace.
struct MCPReviewCard: View {
    @ObservedObject var workspace: MCPWorkspace
    let client: MCPConnection
    let review: MCPConnection.Review

    private var actionLabel: String {
        switch review.action {
        case .adjustments: return "Apply settings"
        case .draft(_, let previous): return previous.isEmpty ? "Load script" : "Replace draft"
        case .shotPlan: return MCPShotPlanReviewCopy.action(replacing: workspace.director.script != nil)
        }
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let expired = review.expires <= .now
            let seconds = max(0, Int(ContinuousClock.now.duration(to: review.expires).components.seconds) + 1)
            VStack(alignment: .leading, spacing: 8) {
                Divider()
                HStack {
                    Text(verbatim: "\(client.label) · connection \(String(client.id.uuidString.prefix(8)))").font(.caption.bold())
                    Spacer()
                    Text(expired ? "Expired" : "Expires in \(seconds)s").font(.caption).foregroundStyle(.secondary)
                }
                details
                HStack {
                    Button("Cancel request") { workspace.cancel(client, id: review.id) }
                    Spacer()
                    Button(actionLabel) { Task { await workspace.accept(client, id: review.id) } }
                        .buttonStyle(.borderedProminent)
                        .disabled(expired || client.pending?.id != review.id)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var details: some View {
        switch review.action {
        case .adjustments(let plan, _):
            Text("Review equipment changes").font(.headline)
            Text(verbatim: plan.summary).textSelection(.enabled)
        case .draft(let text, let previous):
            Text(previous.isEmpty ? "Load into My script?" : "Replace the current My script draft?").font(.headline)
            ScrollView { Text(verbatim: text).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
                .frame(maxHeight: 145)
        case .shotPlan(let plan, _):
            let replacing = workspace.director.script != nil
            Text(MCPShotPlanReviewCopy.headline(replacing: replacing)).font(.headline)
            if replacing {
                Label {
                    Text(MCPShotPlanReviewCopy.explanation(replacing: true))
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            } else {
                Text(MCPShotPlanReviewCopy.explanation(replacing: false))
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    field("Plan title", plan.title)
                    field("Visual idea", plan.look)
                    ForEach(Array(plan.shots.enumerated()), id: \.offset) { index, shot in
                        Divider()
                        Text("Shot \(index + 1) · \(shot.seconds) seconds requested").font(.subheadline.bold())
                        field("Title", shot.title)
                        field("Line", shot.line)
                        field("Framing cue", shot.framing)
                        field("Light cue", shot.light)
                    }
                    Text("Longer spoken lines may extend a shot’s timed duration.")
                        .font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 260)
        }
    }

    private func field(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            if value.isEmpty { Text("(empty)").foregroundStyle(.secondary) }
            else { Text(verbatim: value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
