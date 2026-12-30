import SwiftUI
import StudioCore

/// The menu selects the service and model. Sharing is visible in the inspector.
struct AdvisorMenu: View {
    @ObservedObject var advisor: StudioAdvisor

    private var title: String {
        if advisor.offline { return "Offline demo" }
        if advisor.loading { return "Checking models…" }
        if let model = advisor.model { return advisor.providerName + " · " + model.label }
        if let saved = advisor.selection.modelID { return advisor.providerName + " · " + saved }
        return advisor.providerName
    }

    var body: some View {
        Menu {
            Button("AI off") { advisor.select(provider: "") }
            ForEach(advisor.registry.providers, id: \.id) { provider in
                Button(provider.label) { Task { await advisor.connect(to: provider.id) } }
                    .help("First use enables text and preview images for direction.")
            }
            if !advisor.providerID.isEmpty {
                Divider()
                Button("Refresh models") { Task { await advisor.refresh() } }.disabled(advisor.loading)
                if advisor.model == nil {
                    Text("Saved model · " + (advisor.selection.modelID ?? "Provider default"))
                    Text("Effort · " + (advisor.selection.effort ?? "Provider default"))
                }
                if let catalog = advisor.catalog {
                    if catalog.defaultOnly { Text("Only the default model is available") }
                    if advisor.selection.modelID != nil && advisor.model == nil { Text("Saved model unavailable") }
                    modelChoice("Follow provider default", id: nil)
                    ForEach(catalog.models.filter { $0.invocation != nil }, id: \.id) { model in
                        modelChoice(model.label + " · " + model.id, id: model.id)
                    }
                    if let model = advisor.model, !model.efforts.isEmpty || advisor.selection.effort != nil {
                        Menu("Effort · " + (advisor.selection.effort ?? "Default")) {
                            Button("Provider default") { advisor.select(effort: nil) }
                            ForEach(model.efforts, id: \.self) { level in
                                Button(level) { advisor.select(effort: level) }
                            }
                        }
                    }
                }
                if let answer = advisor.lastAnswer {
                    Divider()
                    Text(answer)
                }
            }
        } label: {
            Text(title).lineLimit(1).truncationMode(.tail)
        }
        .frame(maxWidth: 165, alignment: .trailing)
        .help(title)
        .disabled(advisor.offline || advisor.active)
    }

    private func modelChoice(_ name: String, id: String?) -> some View {
        Button { advisor.select(model: id) } label: {
            if advisor.selection.modelID == id {
                Label(name, systemImage: "checkmark")
            } else {
                Text(name)
            }
        }
    }
}

struct AdvisorAccess: View {
    @ObservedObject var advisor: StudioAdvisor

    private func change(_ mode: AISharingMode) {
        let id = advisor.providerID
        Task {
            guard id == advisor.providerID else { return }
            await advisor.setSharing(mode)
        }
    }

    private func extra(_ key: WritableKeyPath<AIPermissions, Bool>) -> Binding<Bool> {
        let id = advisor.providerID
        return Binding(get: { advisor.permissions[keyPath: key] }, set: { enabled in
            Task {
                guard id == advisor.providerID else { return }
                await advisor.setExtra(key, enabled: enabled)
            }
        })
    }

    var body: some View {
        if !advisor.offline {
            VStack(alignment: .leading, spacing: 8) {
                if advisor.providerID.isEmpty {
                    Text("Choose Codex or Claude Code above. When you ask for direction, it receives your text and preview images to help adjust the shot.")
                        .foregroundStyle(.secondary)
                } else {
                    if advisor.loading {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("Checking \(advisor.providerName)…")
                        }
                    } else {
                        if let message = advisor.status {
                            Label(message, systemImage: "exclamationmark.triangle")
                            if advisor.catalog == nil {
                                Button("Try again") {
                                    let id = advisor.providerID
                                    Task { await advisor.connect(to: id) }
                                }
                                .disabled(advisor.active)
                            }
                        }
                        if advisor.sharingMode != .preview && (advisor.catalog != nil || advisor.status == nil) {
                            Text(advisor.sharingMode == .text
                                 ? "Scripts use text only. Direction also needs preview images."
                                 : "To get direction, share your text and preview images with \(advisor.providerName).")
                                .foregroundStyle(.secondary)
                            Button("Enable direction") { change(.preview) }
                                .disabled(advisor.active)
                        }
                    }
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 8) {
                            Picker("Share with \(advisor.providerName)", selection: Binding(
                                get: { advisor.sharingMode }, set: change)) {
                                ForEach(AISharingMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                            }
                            .pickerStyle(.segmented).labelsHidden()
                            if advisor.sharingMode == .preview {
                                Text("For direction and review, \(advisor.providerName) gets your text, shot details and preview images. No video or audio is sent to AI.")
                                    .foregroundStyle(.secondary)
                                Toggle("Include a preview when writing scripts", isOn: extra(\.scriptImage))
                                Toggle("Alert me when lighting changes", isOn: extra(\.background))
                                Text("Alerts can send a preview image automatically, even during a take. They never change settings.")
                                    .foregroundStyle(.secondary)
                            } else if advisor.sharingMode == .off {
                                Text("Choose Text only to write scripts without sending images.")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.top, 6)
                        .disabled(advisor.active || advisor.loading)
                    } label: {
                        HStack {
                            Text("AI sharing").fontWeight(.medium)
                            Spacer()
                            if advisor.permissions.background {
                                Image(systemName: "bell.fill").accessibilityLabel("Lighting alerts on")
                                    .help("Lighting alerts can send preview images automatically.")
                            }
                            Text(advisor.sharingMode.rawValue).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}
