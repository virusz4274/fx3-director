import SwiftUI

/// Model management stays on the Mac. The reader receives the same frame as
/// regular voice tracking, including when this panel is closed.
struct PrompterIntelligencePicker: View {
    @ObservedObject var session: PrompterSession
    @ObservedObject var models: PrompterModels
    @ObservedObject var hybrid: PrompterHybrid
    @StateObject private var dialog = ModelDialog()

    private final class ModelDialog: ObservableObject {
        @Published var deleting: PrompterIntelligence?
    }

    private var choice: PrompterIntelligence { session.intelligence }
    private var editable: Bool { session.canChangeIntelligence && models.downloading == nil }

    private func supported(_ model: PrompterIntelligence) -> Bool {
        switch model {
        case .regular: true
        case .apple: ApplePrompterMatcher.available
        case .e2b, .e4b: GemmaRuntime.available
        }
    }

    private func menuTitle(_ model: PrompterIntelligence) -> String {
        if !supported(model) { return model.title + " · Unavailable" }
        return model == .e4b ? model.title + " · Recommended" : model.title
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Hybrid intelligence").font(.subheadline.weight(.medium))
            Picker("Hybrid intelligence", selection: Binding(get: { choice }, set: session.chooseIntelligence)) {
                ForEach(PrompterIntelligence.allCases, id: \.self) { model in
                    Text(menuTitle(model)).tag(model).disabled(!supported(model))
                }
            }
            .labelsHidden()
            .disabled(!session.canChangeIntelligence)
            .help("Follow paraphrased lines with a local model. Pause to change models.")

            if let active = models.downloading {
                transfer(active)
            }
            if choice.isGemma && models.downloading != choice {
                files(choice)
            }
            if choice != .regular && session.followsVoice {
                status
            }
            if choice.isGemma, let problem = models.problem {
                Text(problem).foregroundStyle(.secondary).font(.callout)
            }
        }
        .confirmationDialog("Delete \(dialog.deleting?.title ?? "model") from this Mac?",
                            isPresented: Binding(get: { dialog.deleting != nil }, set: { if !$0 { dialog.deleting = nil } }),
                            titleVisibility: .visible, presenting: dialog.deleting) { model in
            Button("Delete model", role: .destructive) { session.deleteModel(model) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Regular voice tracking will continue. You can download the model again later.")
        }
    }

    @ViewBuilder private var status: some View {
        Group {
            if !supported(choice) {
                Text("This model is unavailable. Using regular voice tracking.")
            } else {
                switch hybrid.state {
                case .idle:
                    if choice == .apple || models.installedURL(for: choice) != nil {
                        Text("Follows paraphrases on this Mac. Pauses and cards keep their usual controls.")
                    }
                case .preparing:
                    Text("Preparing \(choice.title)… Regular tracking is available.")
                case .ready:
                    Label("Ready to follow paraphrases", systemImage: "checkmark.circle")
                case .fallback(let reason):
                    Text(reason + " Using regular voice tracking.")
                }
            }
        }
        .font(.callout).foregroundStyle(.secondary)
    }

    @ViewBuilder private func files(_ model: PrompterIntelligence) -> some View {
        let size = model.downloadSize ?? ""
        if let shared = models.sharedURL(for: model) {
            Label("Found on this Mac · \(size)", systemImage: "folder")
                .foregroundStyle(.secondary).help(shared.path)
        } else if models.hasFile(for: model) {
            HStack {
                let installed = models.installedURL(for: model) != nil
                Text(installed ? "Installed · \(size)" : "Damaged model").foregroundStyle(.secondary)
                Spacer()
                Button("Delete…", role: .destructive) { dialog.deleting = model }
                    .disabled(!editable)
            }
        } else if supported(model) {
            HStack {
                Button(models.problem == nil ? "Download \(size)" : "Retry download · \(size)") {
                    session.downloadModel(model)
                }
            }.disabled(!editable)
            Text("Optional download from Google on Hugging Face. Regular tracking works without it.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func transfer(_ model: PrompterIntelligence) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if models.verifying {
                    ProgressView().controlSize(.small)
                    Text("Verifying " + model.title)
                } else {
                    Text(model.title + " · " + models.progress.formatted(.percent))
                }
                Spacer()
                Button("Cancel") { models.cancel() }
            }
            if !models.verifying {
                ProgressView(value: models.progress).accessibilityLabel("Downloading \(model.title)")
            }
        }
    }
}
