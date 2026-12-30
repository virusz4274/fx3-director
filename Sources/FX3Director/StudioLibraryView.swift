import AppKit
import StudioCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor private final class LibraryState: ObservableObject {
    @Published var equipment = false
    @Published var search = ""
    @Published var selected: UUID?
    @Published var editing: SceneDraft?
    @Published var review: SceneReview?
    @Published var working = false
    @Published var message = ""
    @Published var failed = false
    @Published var newName = ""
    @Published var renaming = false
    @Published var deleting = false
    @Published var revision = 0

    func tell(_ text: String = "", error: Bool = false) {
        message = text
        failed = error
    }

    func attempt(_ action: () throws -> Void) {
        tell()
        do { try action() }
        catch { tell(error.localizedDescription, error: true) }
    }

    func choose(_ scene: NamedScene) {
        search = ""
        selected = scene.id
        revision += 1
        editing = nil
    }
}

@MainActor struct StudioLibraryView: View {
    @ObservedObject var director: Director
    @ObservedObject var library: SceneLibrary
    @ObservedObject var lighting: StudioLighting
    @ObservedObject var camera: Camera
    @ObservedObject var obs: OBS
    @StateObject private var ui = LibraryState()
    @Environment(\.dismiss) private var dismiss

    private var matches: [NamedScene] {
        library.scenes.filter { ui.search.isEmpty || $0.recipe.name.localizedCaseInsensitiveContains(ui.search) }
    }
    private var selected: NamedScene? { matches.first { $0.id == ui.selected } }
    private var locked: Bool {
        director.busy != nil || director.editsLocked || director.takeSince != nil || (camera.demo && director.persists)
    }
    private var focused: Bool { ui.editing != nil || ui.review != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker("Library", selection: $ui.equipment) {
                    Text("Scenes").tag(false)
                    Text("Equipment profiles").tag(true)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 295).disabled(focused)
                Spacer()
                if !director.persists { Text("Demo · changes are temporary").foregroundStyle(.orange) }
                Button("Done") { dismiss() }.disabled(focused).keyboardShortcut(.cancelAction)
            }
            Divider()
            if ui.equipment {
                EquipmentProfilesView(director: director)
            } else {
                HStack {
                    Label(lighting.activeProfile.name, systemImage: "camera.aperture").lineLimit(1)
                    Spacer()
                    if director.sceneRecovery != nil && !focused {
                        Button("Review restore…") { ui.attempt { ui.review = try director.reviewRecovery() } }
                            .disabled(locked)
                    }
                }
                if let warning = library.problem { Text(warning).foregroundStyle(.orange) }
                ZStack {
                    browser.opacity(focused ? 0 : 1).allowsHitTesting(!focused)
                        .accessibilityHidden(focused).disabled(focused)
                    if let review = ui.review {
                        reviewPane(review)
                    } else if let draft = Binding($ui.editing) {
                        editor(draft)
                    }
                }
                if !ui.message.isEmpty {
                    Divider()
                    ScrollView {
                        Text(ui.message).foregroundStyle(ui.failed ? Color.orange : Color.secondary)
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 70)
                }
            }
        }
        .padding(20).frame(width: 810, height: 560, alignment: .topLeading)
        .interactiveDismissDisabled(focused)
        .onAppear { ui.selected = library.scenes.first?.id }
        .onChange(of: ui.equipment) { _, _ in ui.tell() }
        .alert("Rename scene", isPresented: $ui.renaming) {
            TextField("Scene name", text: $ui.newName)
            Button("Cancel", role: .cancel) {}
            Button("Rename") {
                if let scene = selected {
                    ui.attempt { try library.rename(scene.id, to: ui.newName); ui.search = ""; ui.revision += 1 }
                }
            }
        }
        .confirmationDialog("Delete “\(selected?.recipe.name ?? "")”?", isPresented: $ui.deleting, titleVisibility: .visible) {
            Button("Delete scene", role: .destructive) {
                guard let scene = selected else { return }
                ui.attempt {
                    try library.delete(scene.id)
                    ui.selected = library.scenes.first?.id
                    ui.search = ""
                }
            }
        }
    }

    private var browser: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading) {
                Button { ui.attempt { ui.editing = try director.captureScene() } } label: {
                    Label("New scene from setup", systemImage: "plus").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).disabled(locked || library.problem != nil)
                TextField("Search scenes", text: $ui.search).textFieldStyle(.roundedBorder)
                List(selection: $ui.selected) {
                    ForEach(matches) { scene in
                        Text(scene.recipe.name).lineLimit(2).tag(scene.id)
                    }
                }.listStyle(.bordered)
                HStack {
                    Button("Import…") { importFile() }
                    Menu("Copy from slot") {
                        ForEach(Slot.allCases) { slot in
                            Button("\(slot.rawValue) · \(director.sets[slot].name)") {
                                ui.tell()
                                ui.editing = SceneDraft(director.sets[slot])
                            }
                        }
                    }
                }.disabled(locked || library.problem != nil)
            }.frame(width: 225)
            Divider()
            if let scene = selected {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text(scene.recipe.name).font(.title2.bold()).lineLimit(2)
                        Spacer()
                        Menu("Manage") {
                            Button("Rename…") { ui.newName = scene.recipe.name; ui.renaming = true }
                            Button("Duplicate") { ui.attempt { ui.choose(try library.duplicate(scene.id)) } }
                            Button("Edit included settings…") {
                                ui.tell()
                                ui.editing = SceneDraft(scene.recipe, id: scene.id, includesGrade: scene.includesGrade)
                            }
                            Button("Update from current setup…") {
                                ui.attempt { ui.editing = try director.captureScene(replacing: scene) }
                            }
                            Divider()
                            Button("Export…") { exportFile(scene) }
                            Button("Delete…", role: .destructive) { ui.deleting = true }
                        }.fixedSize().disabled(locked)
                    }
                    SceneInspector(scene: scene, thumbnail: library.pictureURL(for: scene), locked: locked) { draft in
                        ui.tell()
                        ui.review = director.review(draft.recipe, includesGrade: draft.includesGrade)
                    }.id("\(scene.id)-\(ui.revision)")
                }.frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ContentUnavailableView("Choose a scene", systemImage: "rectangle.stack",
                    description: Text("Capture the current camera and lights, import a scene or copy a Day or Night slot."))
            }
        }
    }

    private func editor(_ draft: Binding<SceneDraft>) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(draft.wrappedValue.id == nil ? "New scene" : "Update scene").font(.headline)
                TextField("Scene name", text: draft.name).textFieldStyle(.roundedBorder)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Only checked settings will be saved. Your devices stay as they are.").foregroundStyle(.secondary)
                    ForEach(draft.wrappedValue.warnings, id: \.self) { Text($0).foregroundStyle(.orange) }
                    SceneFields(draft: draft, editing: true)
                    if let image = draft.wrappedValue.picture, director.persists {
                        HStack {
                            Image(decorative: image, scale: 1).resizable().scaledToFit().frame(width: 104, height: 62)
                            Toggle("Save this reference picture locally", isOn: draft.keepPicture)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("Cancel") { ui.editing = nil; ui.tell() }
                Spacer()
                if draft.wrappedValue.empty { Text("Select a setting to save.").foregroundStyle(.secondary) }
                Button(draft.wrappedValue.id == nil ? "Save scene" : "Update scene") {
                    let item = draft.wrappedValue
                    ui.attempt {
                        ui.choose(try library.save(id: item.id, recipe: item.recipe, includesGrade: item.includesGrade,
                                                   picture: item.keepPicture ? item.picture : nil))
                        ui.tell("Scene saved.")
                    }
                }.disabled(locked || draft.wrappedValue.empty).buttonStyle(.borderedProminent)
            }
        }
    }

    private func reviewPane(_ review: SceneReview) -> some View {
        let restore = review.recoveryID != nil
        return VStack(alignment: .leading, spacing: 12) {
            Text(restore ? "Restore confirmed changes" : "Review “\(review.recipe.name)”").font(.title2.bold())
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(restore ? "Only previously observed values are available for restore." :
                         "Review the current readings and requested values. Changes run in order and can stop partway through.")
                        .foregroundStyle(.secondary)
                    ForEach(review.problems, id: \.self) { Text($0).foregroundStyle(.orange) }
                    ForEach(review.warnings, id: \.self) { Text($0).foregroundStyle(.yellow) }
                    ForEach(review.changes, id: \.self) { Text($0).monospacedDigit() }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("Back") { ui.review = nil; ui.tell() }.disabled(ui.working)
                Button("Refresh") {
                    ui.attempt {
                        ui.review = try restore ? director.reviewRecovery() : director.review(review.recipe, includesGrade: review.includesGrade)
                    }
                }.disabled(locked || ui.working)
                Spacer()
                if ui.working { ProgressView().controlSize(.small) }
                Button(restore ? "Restore" : "Apply scene") {
                    ui.working = true
                    let count = director.notes.count
                    Task {
                        defer { ui.working = false }
                        do {
                            let results = try await director.applyScene(review)
                            ui.review = nil
                            ui.tell(([restore ? "Restored confirmed settings." : "Applied “\(review.recipe.name)”."] + results).joined(separator: "\n"))
                        } catch {
                            let progress = director.notes.dropFirst(count).map(\.text)
                            ui.review = nil
                            ui.tell(([error.localizedDescription] + progress + ["Check device readings before retrying."]).joined(separator: "\n"), error: true)
                        }
                    }
                }.buttonStyle(.borderedProminent).disabled(!review.problems.isEmpty || locked || ui.working)
            }
        }
    }

    private func importFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.message = "Adds a new scene to your library. No settings are applied."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        ui.attempt { ui.choose(try library.importScene(from: url)) }
    }

    private func exportFile(_ scene: NamedScene) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Scene.json"
        panel.message = "Shares the name and settings. Reference pictures and equipment assignments stay on this Mac."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        ui.attempt { try library.exportScene(scene.id, to: url); ui.tell("Exported \(url.lastPathComponent).") }
    }
}
