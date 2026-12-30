import SwiftUI
import StudioCore

/// Keeps model choices and sharing controls in the existing Director menu.
struct AdvisorMenu: View {
    @ObservedObject var advisor: StudioAdvisor

    private func sharing(_ name: String, _ path: WritableKeyPath<AIPermissions, Bool>) -> some View {
        Toggle(name, isOn: Binding(get: { advisor.permissions[keyPath: path] }, set: { advisor.permit(path, $0) }))
            .disabled(!advisor.canChangePermission(path))
    }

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
                Button(provider.label) {
                    advisor.select(provider: provider.id)
                    Task { await advisor.refresh() }
                }
            }
            if !advisor.providerID.isEmpty {
                Divider()
                Button("Refresh models") { Task { await advisor.refresh() } }.disabled(advisor.loading)
                if advisor.model == nil {
                    Text("Saved model · " + (advisor.selection.modelID ?? "Provider default"))
                    Text("Effort · " + (advisor.selection.effort ?? "Provider default"))
                }
                if let catalog = advisor.catalog {
                    if catalog.defaultOnly { Text("Catalogue unavailable · CLI default only") }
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
                } else if !advisor.loading {
                    Text("Refresh models to verify saved choices and enable new sharing.")
                }
                Divider()
                Group {
                    sharing("Share text with " + advisor.providerName, \.text)
                    sharing("Share stills", \.stills)
                    sharing("Include a still when writing scripts", \.scriptImage)
                    sharing("Allow automatic lighting advice", \.background)
                }
                if let status = advisor.status { Text(status) }
                if let answer = advisor.lastAnswer { Text(answer) }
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
