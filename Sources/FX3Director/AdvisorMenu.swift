import SwiftUI
import StudioCore

private final class AdvisorDialog: ObservableObject {
    @Published var showingOptions = false
}

/// Keep the provider, sharing level and setup issues visible while shooting.
struct AdvisorMenu: View {
    @ObservedObject var advisor: StudioAdvisor
    @ObservedObject var director: Director
    @StateObject private var dialog = AdvisorDialog()

    private var title: String {
        if advisor.offline { return "Offline demo" }
        if advisor.providerID.isEmpty { return "AI off" }
        return advisor.providerName + " · " + advisor.sharingMode.rawValue
    }

    var body: some View {
        HStack {
            Text("Director").font(.title2.bold())
            Spacer()
            Button { dialog.showingOptions = true } label: {
                HStack(spacing: 5) {
                    if advisor.permissions.background {
                        Image(systemName: "bell.fill").accessibilityLabel("Lighting alerts on")
                    }
                    Text(title).lineLimit(1)
                    Image(systemName: "chevron.down").font(.caption)
                }
            }
            .accessibilityHint("Open Director options for AI, sharing and voice")
            .help("Director options · AI provider, model, sharing and voice")
            .popover(isPresented: $dialog.showingOptions, arrowEdge: .leading) {
                options
            }
        }
        if let problem = advisor.preferencesProblem {
            Label(problem, systemImage: "exclamationmark.triangle")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        if !advisor.offline {
            VStack(alignment: .leading, spacing: 6) {
                if advisor.providerID.isEmpty {
                    Text("Choose an AI provider above to write a script or get direction.")
                        .foregroundStyle(Color.primary.opacity(0.76))
                } else {
                    connectionStatus
                    if !advisor.loading && advisor.sharingMode != .preview && (advisor.catalog != nil || advisor.status == nil) {
                        Text(advisor.sharingMode == .text
                             ? "Scripts use text only. Direction also needs preview images."
                             : "To get direction, share your text and preview images with \(advisor.providerName).")
                            .foregroundStyle(Color.primary.opacity(0.76))
                        Button("Enable direction") { change(.preview) }.disabled(advisor.active)
                    }
                }
            }
            .font(.callout).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var connectionStatus: some View {
        if advisor.loading {
            HStack {
                ProgressView().controlSize(.small)
                Text("Checking \(advisor.providerName)…")
            }
        } else if let message = advisor.status {
            Label(message, systemImage: "exclamationmark.triangle")
            if advisor.catalog == nil {
                Button("Try again") {
                    let id = advisor.providerID
                    Task { await advisor.connect(to: id) }
                }.disabled(advisor.active)
            }
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !advisor.offline {
                Text("AI provider").font(.headline)
                Picker("AI provider", selection: Binding(get: { advisor.providerID }, set: { id in
                    if id.isEmpty { advisor.select(provider: "") }
                    else { Task { await advisor.connect(to: id) } }
                })) {
                    Text("AI off").tag("")
                    ForEach(advisor.registry.providers, id: \.id) { provider in
                        Text(provider.label).tag(provider.id)
                    }
                }.labelsHidden().pickerStyle(.segmented).disabled(advisor.active)
                Text("First use of a new provider enables text and preview images for direction.")
                    .font(.callout).foregroundStyle(Color.primary.opacity(0.76))
                if !advisor.providerID.isEmpty {
                    connectionStatus
                    modelMenu
                    Divider()
                    sharing.disabled(advisor.active || advisor.loading)
                }
                Divider()
            }
            Text("Voice").font(.headline)
            Toggle("Listen for “Director”", isOn: $director.listening)
                .disabled(StudioStorage.offline || (director.prompting && !director.listening))
            if director.prompting {
                Text("Voice commands pause while the prompter is in use.")
                    .font(.callout).foregroundStyle(Color.primary.opacity(0.76))
            }
            Toggle("Speak notes", isOn: $director.speak)
        }
        .padding(16).frame(width: 340, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var modelMenu: some View {
        let label = advisor.model?.label ?? advisor.selection.modelID ?? "Provider default"
        return HStack {
            Text("Model")
            Spacer()
            Menu {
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
            } label: {
                Text(label).lineLimit(1).truncationMode(.tail)
            }
            .help(label)
            .disabled(advisor.active || advisor.loading)
        }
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

    private var sharing: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("AI sharing").font(.headline)
            Picker("Share with \(advisor.providerName)", selection: Binding(
                get: { advisor.sharingMode }, set: change)) {
                ForEach(AISharingMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
            if advisor.sharingMode == .preview {
                Text("For direction and review, \(advisor.providerName) gets text, shot details and preview images. No video or audio is sent to AI.")
                    .font(.callout).foregroundStyle(Color.primary.opacity(0.76))
                Toggle("Include a preview when writing scripts", isOn: extra(\.scriptImage))
                Toggle("Alert me when lighting changes", isOn: extra(\.background))
                Text("Alerts can send preview images automatically, even during a take. They never change settings.")
                    .font(.callout).foregroundStyle(Color.primary.opacity(0.76))
            } else if advisor.sharingMode == .off {
                Text("Choose Text only to write scripts without sending images.")
                    .font(.callout).foregroundStyle(Color.primary.opacity(0.76))
            }
        }
    }
}
