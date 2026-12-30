import StudioCore
import SwiftUI

@MainActor private final class SceneChoice: ObservableObject {
    @Published var draft: SceneDraft
    init(_ scene: NamedScene) {
        draft = SceneDraft(scene.recipe, id: scene.id, includesGrade: scene.includesGrade)
    }
}

@MainActor struct SceneInspector: View {
    @StateObject private var choice: SceneChoice
    let thumbnail: URL?
    let locked: Bool
    let review: (SceneDraft) -> Void

    init(scene: NamedScene, thumbnail: URL?, locked: Bool, review: @escaping (SceneDraft) -> Void) {
        _choice = StateObject(wrappedValue: SceneChoice(scene))
        self.thumbnail = thumbnail
        self.locked = locked
        self.review = review
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let thumbnail, let image = NSImage(contentsOf: thumbnail) {
                    Image(nsImage: image).resizable().scaledToFit().frame(maxHeight: 136)
                        .accessibilityLabel("Scene reference")
                }
                Text("Select what to apply this time. Your saved scene stays unchanged.").foregroundStyle(.secondary)
                SceneFields(draft: $choice.draft, editing: false)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        HStack {
            if choice.draft.empty {
                Text("Select a setting to review.").foregroundStyle(.secondary)
            }
            Spacer()
            Button("Review changes…") { review(choice.draft) }
                .buttonStyle(.borderedProminent).disabled(locked || choice.draft.empty)
        }
    }
}

/// Keep fine-grained selection available without asking a creator to configure
/// every field just to save the picture and lights they already have.
@MainActor struct SetupContents: View {
    @Binding var draft: SceneDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !draft.source.camera.isEmpty {
                Toggle(draft.source.cameraName ?? "Camera", isOn: Binding(
                    get: { !draft.cameraKeys.isEmpty },
                    set: { draft.cameraKeys = $0 ? Set(draft.source.camera.keys) : [] }))
                    .font(.headline)
                Text("\(draft.cameraKeys.count) of \(draft.source.camera.count) camera settings")
                    .font(.callout).foregroundStyle(.secondary).padding(.leading, 20)
            }
            if !draft.suggestedLights.isEmpty {
                Text("New light roles are saved in this equipment profile only for the lights you include.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ForEach(draft.source.sceneLights, id: \.role) { light in
                let role = light.role
                let name = draft.lightNames[role] ?? role.capitalized
                let patch = draft.patches[role]
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Toggle(name, isOn: Binding(
                        get: { draft.patches[role]?.isEmpty == false },
                        set: { draft.patches[role] = $0 ? light.change : nil }))
                        .font(.headline)
                    Text(role.capitalized + (draft.suggestedLights[role] == nil ? "" : " · Suggested"))
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    if let patch, !patch.isEmpty {
                        Text(patch.summary).monospacedDigit()
                    }
                }
            }
            Toggle("Monitor look and colour corrections", isOn: $draft.includesGrade)
            Divider()
            DisclosureGroup("Choose individual settings") {
                SceneFields(draft: $draft, editing: true).padding(.top, 10)
            }
        }.toggleStyle(.checkbox)
    }
}

@MainActor struct SceneFields: View {
    @Binding var draft: SceneDraft
    let editing: Bool

    private func cameraChoice(_ key: String) -> Binding<Bool> {
        .init(get: { draft.cameraKeys.contains(key) }, set: { enabled in
            if enabled { draft.cameraKeys.insert(key) }
            else { draft.cameraKeys.remove(key) }
        })
    }

    private func field<T>(_ light: SceneLight, _ path: WritableKeyPath<LightPatch, T?>) -> Binding<Bool> {
        .init(get: { draft.patches[light.role]?[keyPath: path] != nil }, set: { enabled in
            var patch = draft.patches[light.role] ?? LightPatch()
            patch[keyPath: path] = enabled ? light.change[keyPath: path] : nil
            draft.patches[light.role] = patch
        })
    }

    private func optional(_ role: String) -> Binding<Bool> {
        .init(get: { !draft.required.contains(role) }, set: { optional in
            if optional { draft.required.remove(role) } else { draft.required.insert(role) }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !draft.source.camera.isEmpty {
                Label(draft.source.cameraName ?? "Camera", systemImage: "camera").font(.headline)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), alignment: .leading)], alignment: .leading, spacing: 8) {
                    ForEach(Setting.allCases.map(\.rawValue) + ["compensation"], id: \.self) { key in
                        if let value = draft.source.camera[key] {
                            Toggle("\(sceneSettingTitle(key)) · \(value)", isOn: cameraChoice(key)).monospacedDigit()
                        }
                    }
                }
                if draft.cameraKeys.contains("kelvin") {
                    Text("Applying temperature also selects Kelvin white balance.").font(.caption).foregroundStyle(.secondary)
                }
            }
            ForEach(draft.source.sceneLights, id: \.role) { light in
                Divider()
                HStack {
                    Label(draft.lightNames[light.role].map { "\($0) · \(light.role.capitalized)" } ?? light.role.capitalized,
                          systemImage: "lightbulb").font(.headline)
                    Spacer()
                    if editing {
                        Toggle("Optional", isOn: optional(light.role))
                            .help("Skip this role when the light is unavailable.")
                    } else {
                        Text(light.required ? "Required" : "Optional").foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 12) {
                    if let power = light.change.power {
                        Toggle(power ? "Power on" : "Power off", isOn: field(light, \.power))
                    }
                    if let brightness = light.change.brightness {
                        Toggle(LightPatch(brightness: brightness).summary, isOn: field(light, \.brightness))
                    }
                    if let colour = light.change.colour {
                        Toggle(LightPatch(colour: colour).summary, isOn: field(light, \.colour))
                    }
                }
            }
            if draft.offersGrade {
                Divider()
                Toggle("Look · \(draft.source.grade.rawValue) and colour corrections", isOn: $draft.includesGrade)
            }
        }.toggleStyle(.checkbox)
    }
}
