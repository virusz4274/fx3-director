import AppKit
import StudioCore
import SwiftUI
import UniformTypeIdentifiers

enum LibraryAction { case browse, save, reviewLast }

@MainActor final class LibraryState: ObservableObject {
    @Published var equipment = false
    @Published var search = ""
    @Published var selected: UUID?
    @Published private var activeDraft: SceneDraft?
    private var editID = UUID()
    @Published var review: SceneReview?
    @Published var working = false
    @Published var message = ""
    @Published var failed = false
    @Published var newName = ""
    @Published var renaming = false
    @Published var deleting = false
    @Published var confirmingUpdate = false
    @Published var revision = 0

    // Two consecutive new scenes both have a nil scene ID. Give each edit
    // its own identity so late field commits cannot touch the next draft.
    var editing: SceneDraft? {
        get { activeDraft }
        set {
            editID = UUID()
            activeDraft = newValue
        }
    }

    // AppKit may still read the field while SwiftUI removes the editor.
    var editorBinding: Binding<SceneDraft>? {
        guard let draft = activeDraft else { return nil }
        let id = editID
        return Binding(get: {
            guard self.editID == id, let active = self.activeDraft else { return draft }
            return active
        }, set: { value in
            guard self.editID == id, self.activeDraft != nil else { return }
            self.activeDraft = value
        })
    }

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
    var action: LibraryAction = .browse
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
                }.pickerStyle(.segmented).labelsHidden().fixedSize().disabled(focused)
                Spacer()
                if !director.persists {
                    Label("Demo · changes are temporary", systemImage: "info.circle").foregroundStyle(.secondary)
                }
                Button("Done") { dismiss() }.disabled(focused).keyboardShortcut(.cancelAction)
            }
            Divider()
            if ui.equipment {
                EquipmentProfilesView(director: director)
            } else {
                HStack {
                    Label("Equipment", systemImage: "camera.aperture").foregroundStyle(.secondary)
                    Text(lighting.activeProfile.name).fontWeight(.medium).lineLimit(1).help(lighting.activeProfile.name)
                    Spacer()
                    if director.sceneRecovery != nil && !focused {
                        Button("Review restore…") { ui.attempt { ui.review = try director.reviewRecovery() } }
                            .disabled(locked)
                    }
                }
                if let warning = library.problem { Label(warning, systemImage: "exclamationmark.triangle.fill") }
                ZStack {
                    browser.opacity(focused ? 0 : 1).allowsHitTesting(!focused)
                        .accessibilityHidden(focused).disabled(focused)
                    if let review = ui.review {
                        reviewPane(review)
                    } else if let draft = ui.editorBinding {
                        editor(draft)
                    }
                }
                if !ui.message.isEmpty {
                    Divider()
                    ScrollView {
                        Label {
                            Text(ui.message).textSelection(.enabled)
                        } icon: {
                            Image(systemName: ui.failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(ui.failed ? Color.orange : Color.green)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 70)
                }
            }
        }
        .padding(20).frame(width: 810, height: 560, alignment: .topLeading)
        .interactiveDismissDisabled(focused)
        .onAppear {
            guard ui.selected == nil, !focused else { return }
            ui.selected = library.lastSetup?.id
            switch action {
            case .browse: break
            case .save: startSetup()
            case .reviewLast:
                if let scene = library.lastSetup {
                    ui.review = director.review(scene.recipe, includesGrade: scene.includesGrade)
                }
            }
        }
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
                    ui.selected = library.lastSetup?.id
                    ui.search = ""
                }
            }
        }
    }

    private func startSetup() {
        guard !locked, library.problem == nil else { return }
        ui.attempt { ui.editing = try director.captureScene(suggestRoles: true) }
    }

    private var browser: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                Button(action: startSetup) {
                    HStack(spacing: 6) {
                        Image(systemName: "plus").accessibilityHidden(true)
                        Text("Save this setup")
                    }.frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).disabled(locked || library.problem != nil)
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("Search scenes", text: $ui.search).textFieldStyle(.plain)
                    if !ui.search.isEmpty {
                        Button { ui.search = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.borderless).accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 8).frame(height: 28)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                List(selection: $ui.selected) {
                    ForEach(matches) { scene in
                        Label(scene.recipe.name, systemImage: "rectangle.stack")
                            .lineLimit(2).help(scene.recipe.name).padding(.vertical, 4).tag(scene.id)
                    }
                }.listStyle(.sidebar).scrollContentBackground(.hidden)
                    .accessibilityLabel("Saved scenes")
                HStack(spacing: 8) {
                    Button(action: importFile) { Text("Import…").frame(maxWidth: .infinity) }
                    Menu("Copy from slot") {
                        if director.sets.available {
                            ForEach(Slot.allCases) { slot in
                                Button("\(slot.rawValue) · \(director.sets[slot].name)") {
                                    ui.attempt { ui.editing = try SceneDraft(director.sets.recipe(for: slot)) }
                                }
                            }
                        }
                    }.fixedSize().disabled(!director.sets.available)
                }.disabled(locked || library.problem != nil)
            }.frame(width: 232)
            Divider()
            if let scene = selected {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .top) {
                        Text(scene.recipe.name).font(.title2.bold()).lineLimit(2).help(scene.recipe.name)
                            .frame(minHeight: 24)
                        Spacer()
                        Menu("Manage") {
                            Button("Rename…") { ui.newName = scene.recipe.name; ui.renaming = true }
                            Button("Duplicate") { ui.attempt { ui.choose(try library.duplicate(scene.id)) } }
                            Button("Edit included settings…") {
                                ui.tell()
                                ui.editing = SceneDraft(scene.recipe, id: scene.id, includesGrade: scene.includesGrade)
                            }
                            Button("Update from current setup…") {
                                ui.attempt { ui.editing = try director.captureScene(replacing: scene, suggestRoles: true) }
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
                emptyDetail.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder private var emptyDetail: some View {
        if library.problem != nil {
            ContentUnavailableView("Scene library unavailable", systemImage: "exclamationmark.triangle")
        } else if library.scenes.isEmpty {
            ContentUnavailableView("Save your first scene", systemImage: "rectangle.stack.badge.plus",
                description: Text("Choose Save this setup to remember your camera, lights and monitor look. Review the scene before applying it next time."))
        } else if matches.isEmpty {
            ContentUnavailableView {
                Label("No matching scenes", systemImage: "magnifyingglass")
            } description: {
                Text("Try a different scene name.")
            } actions: {
                Button("Clear search") { ui.search = "" }
            }
        } else {
            ContentUnavailableView("Choose a scene", systemImage: "rectangle.stack",
                description: Text("Select a scene to see its settings and review changes before applying them."))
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
                    Text("Saving leaves your devices unchanged.").foregroundStyle(.secondary)
                    ForEach(draft.wrappedValue.warnings, id: \.self) { Label($0, systemImage: "exclamationmark.triangle") }
                    if draft.wrappedValue.capturedProfile != nil {
                        SetupContents(draft: draft)
                    } else {
                        SceneFields(draft: draft, editing: true)
                    }
                    if let image = draft.wrappedValue.picture, director.persists {
                        HStack {
                            Image(decorative: image, scale: 1).resizable().scaledToFit().frame(width: 104, height: 62)
                            Toggle("Save this reference picture locally", isOn: draft.keepPicture)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("Cancel") { ui.editing = nil; ui.tell() }.keyboardShortcut(.cancelAction)
                Spacer()
                Text(draft.wrappedValue.empty ? "Select a setting to save." : draft.wrappedValue.summary)
                    .lineLimit(1).foregroundStyle(.secondary)
                Button(draft.wrappedValue.id == nil ? "Save scene" : "Update scene") {
                    guard let item = ui.editing else { return }
                    if item.removals.isEmpty { saveScene(item) }
                    else { ui.confirmingUpdate = true }
                }.disabled(locked || draft.wrappedValue.empty || draft.wrappedValue.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .buttonStyle(.borderedProminent)
                .confirmationDialog("Update the scene without unavailable settings?", isPresented: $ui.confirmingUpdate,
                                    titleVisibility: .visible, presenting: ui.editing) { item in
                    Button("Update scene", role: .destructive) { saveScene(item) }.disabled(locked)
                    Button("Cancel", role: .cancel) {}
                } message: { item in
                    Text(item.removals.joined(separator: "\n"))
                }
            }
        }
    }

    private func saveScene(_ item: SceneDraft) {
        guard !locked, !item.empty else { return }
        ui.attempt {
            let saved = try director.saveSetup(item)
            ui.choose(saved)
            ui.tell("Saved “\(saved.recipe.name)”. \(item.summary).")
        }
    }

    private func reviewPane(_ review: SceneReview) -> some View {
        let restore = review.recoveryID != nil
        return VStack(alignment: .leading, spacing: 12) {
            Text(restore ? "Restore confirmed changes" : "Review “\(review.recipe.name)”").font(.title2.bold())
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    Text(restore ? "Only previously observed values are available for restore." :
                         "Review the current readings and requested values. Changes run in order and can stop partway through.")
                        .foregroundStyle(.secondary)
                    ForEach(review.problems, id: \.self) { problem in
                        Label { Text(problem) } icon: { Image(systemName: "xmark.octagon.fill").foregroundStyle(.red) }
                    }
                    ForEach(review.warnings, id: \.self) { warning in
                        Label { Text(warning) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    }
                    if !review.changes.isEmpty {
                        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
                            GridRow {
                                Text("Setting")
                                Text("Current")
                                Text("Requested")
                            }.font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                            ForEach(review.changes.indices, id: \.self) { index in
                                let change = review.changes[index]
                                Divider().gridCellUnsizedAxes(.horizontal)
                                GridRow(alignment: .firstTextBaseline) {
                                    Text(change.setting).frame(maxWidth: .infinity, alignment: .leading)
                                    Text(change.current).frame(maxWidth: .infinity, alignment: .leading)
                                    Text(change.requested).frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .accessibilityElement(children: .combine)
                                .accessibilityLabel("\(change.setting), current \(change.current), requested \(change.requested)")
                            }
                        }.monospacedDigit().textSelection(.enabled)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("Back") { ui.review = nil; ui.tell() }.disabled(ui.working).keyboardShortcut(.cancelAction)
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
