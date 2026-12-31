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
                    Text(workspace.approvedCount == 0 ? "Ready" : "\(workspace.approvedCount) connected")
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
                    Text("Approve each connection to share equipment readings and recording status. The chat may send results to its AI provider. Images and changes require separate approval here.")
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
                                Button("Disconnect all") { workspace.revokeAll() }
                            }
                            ForEach(workspace.clients) { client in connection(client) }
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
            Text("Allow connections, then restart the client and ask “What’s connected in my studio?” Match the six-digit code here. Client names are self-reported.")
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
        if selected != .add { workspace.revokeAll() }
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
                    Text(client.code).monospacedDigit().textSelection(.enabled)
                    Spacer()
                    if !client.approved {
                        Button("Allow status") { workspace.approve(client) }.buttonStyle(.borderedProminent)
                    }
                    Button(client.approved ? "Revoke" : "Deny") { workspace.revoke(client) }
                }
                if !client.lastRequest.isEmpty {
                    Text("Last request · \(client.lastRequest)").font(.caption).foregroundStyle(.secondary)
                }
                if client.approved {
                    HStack {
                        Toggle("Exposure readings", isOn: Binding(get: { client.stats }, set: {
                            client.stats = $0
                            workspace.objectWillChange.send()
                        }))
                        Spacer()
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            Button(client.still == nil ? "Share one still" : "Cancel still sharing") {
                                if client.still == nil { workspace.allowStill(client) }
                                else { client.still = nil; workspace.objectWillChange.send() }
                            }.disabled(client.still == nil && workspace.previewSource == nil)
                        }
                    }
                    if client.still != nil { Text("The next preview request within 30 seconds receives one JPEG.").font(.caption) }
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
                        Text("Only camera and light settings are shared. Names, pictures and notes stay private.").font(.caption)
                    }
                    if let review = client.pending { reviewRow(client, review) }
                }
            }.padding(6).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func reviewRow(_ client: MCPConnection, _ review: MCPConnection.Review) -> some View {
        Divider()
        switch review.action {
        case .adjustments(let plan, _):
            Text("Review equipment changes").font(.headline)
            Text(verbatim: plan.summary).textSelection(.enabled)
        case .draft(let text, let previous):
            Text(previous.isEmpty ? "Load into My script?" : "Replace the current My script draft?").font(.headline)
            ScrollView { Text(verbatim: text).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
                .frame(maxHeight: 145)
        }
        HStack {
            Button("Cancel request") { workspace.cancel(client, id: review.id) }
            Spacer()
            Button("Apply") { Task { await workspace.accept(client, id: review.id) } }
                .buttonStyle(.borderedProminent)
        }
    }
}
