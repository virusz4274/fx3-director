import StudioCore
import SwiftUI

@MainActor struct EquipmentProfilesView: View {
    @ObservedObject private var director: Director
    @ObservedObject private var lighting: StudioLighting
    @ObservedObject private var camera: Camera
    @ObservedObject private var obs: OBS
    @StateObject private var editor = Editor()

    @MainActor private final class Editor: ObservableObject {
        @Published var operation: Operation?
        @Published var name = ""
        @Published var includeCamera = false
        @Published var preferredCamera: EquipmentProfile.CameraPin?
        @Published var deleting: EquipmentProfile?
        @Published var problem: String?
    }

    private enum Operation: String { case create = "New", duplicate = "Duplicate", rename = "Rename" }

    init(director: Director) {
        self.director = director
        lighting = director.lighting
        camera = director.camera
        obs = director.obs
    }

    private var profile: EquipmentProfile { lighting.activeProfile }
    private var pin: EquipmentProfile.CameraPin? {
        camera.isReady ? .init(sourceID: camera.source.id, identity: camera.stableIdentity) : nil
    }
    private var locked: Bool {
        director.busy != nil || camera.busy || obs.active || !lighting.canEditProfiles
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Profiles stay on this Mac. Switching profiles leaves device settings unchanged.", systemImage: "info.circle")
                .foregroundStyle(.secondary)
            if let message = lighting.profileFreshnessProblem ?? editor.problem {
                Label(message, systemImage: "exclamationmark.triangle.fill")
            } else if locked {
                Text("Finish the current operation before changing profiles.").foregroundStyle(.secondary)
            }
            HStack(alignment: .top, spacing: 16) {
                profileList.frame(width: 232)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(profile.name).font(.title2.bold()).textSelection(.enabled)
                        cameraPanel
                        Divider()
                        sectionHeading("Light assignments", symbol: "lightbulb")
                        Text("Connect lamps in Lights, then assign their roles here. Moving a light to another role clears its AI permission.")
                            .font(.callout).foregroundStyle(.secondary)
                        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 7) {
                            ForEach(StudioLighting.roles, id: \.self) { role in roleRow(role) }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }.disabled(locked)
        }
        .alert("Delete this equipment profile?", isPresented: Binding(
            get: { editor.deleting != nil }, set: { if !$0 { editor.deleting = nil } }
        ), presenting: editor.deleting) { item in
            Button("Delete", role: .destructive) { submit(.delete(item.id)) }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text("This removes “\(item.name)” and its assignments. Saved scenes and connected devices stay unchanged.")
        }
    }

    private var profileList: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Profiles").font(.title2.bold())
            ScrollView {
                ForEach(lighting.profiles) { item in
                    HStack {
                        Button { submit(.select(item.id)) } label: {
                            HStack {
                                Image(systemName: item.id == profile.id ? "checkmark.circle.fill" : "circle")
                                    .frame(width: 16)
                                    .foregroundStyle(item.id == profile.id ? Color.accentColor : .secondary)
                                Text(item.name).lineLimit(2).multilineTextAlignment(.leading)
                                    .fontWeight(item.id == profile.id ? .semibold : .regular)
                                Spacer()
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).help(item.name)
                            .accessibilityLabel(item.name)
                            .accessibilityValue(item.id == profile.id ? "Active profile" : "")
                        if item.id != profile.id {
                            Button { editor.deleting = item } label: { Image(systemName: "trash") }
                                .help("Delete \(item.name)").accessibilityLabel("Delete \(item.name)").buttonStyle(.borderless)
                        }
                    }.padding(.vertical, 5)
                }
            }.disabled(editor.operation != nil)
            Divider()
            if let operation = editor.operation {
                Text("\(operation.rawValue) profile").font(.headline)
                TextField("Profile name", text: $editor.name).textFieldStyle(.roundedBorder)
                if operation == .create, editor.preferredCamera != nil {
                    Toggle("Include current camera", isOn: $editor.includeCamera)
                    if editor.includeCamera && pin != editor.preferredCamera {
                        Text("Camera changed. Uncheck or start again.").font(.caption)
                    }
                }
                if operation != .rename {
                    Text("Copies this setup’s light assignments with AI adjustments off.").font(.caption)
                }
                HStack {
                    Button("Cancel") { editor.operation = nil; editor.problem = nil }
                    Spacer()
                    Button("Save") {
                        switch operation {
                        case .create: submit(.create(editor.name, camera: editor.includeCamera ? pin : nil))
                        case .duplicate: submit(.duplicate(editor.name))
                        case .rename: submit(.rename(editor.name))
                        }
                    }.buttonStyle(.borderedProminent)
                        .disabled(editor.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                                  editor.includeCamera && (pin == nil || pin != editor.preferredCamera))
                }
            } else {
                HStack(spacing: 8) {
                    Button { begin(.create) } label: { Text("New").frame(maxWidth: .infinity) }
                    Button("Duplicate") { begin(.duplicate) }.fixedSize()
                    Button("Rename") { begin(.rename) }.fixedSize()
                }
            }
        }
    }

    private func begin(_ action: Operation) {
        editor.name = action == .rename ? profile.name : ""
        editor.preferredCamera = pin
        editor.includeCamera = action == .create && pin != nil
        editor.operation = action
        editor.problem = nil
    }

    private func submit(_ change: EquipmentChange) {
        do {
            try lighting.changeProfile(change)
            editor.problem = nil
            editor.operation = nil
        } catch { editor.problem = error.localizedDescription }
    }

    private func sectionHeading(_ title: LocalizedStringKey, symbol: String) -> some View {
        Label { Text(title) } icon: { Image(systemName: symbol).frame(width: 18) }
            .font(.headline)
    }

    private var cameraPanel: some View {
        VStack(alignment: .leading, spacing: 7) {
            sectionHeading("Camera", symbol: "camera")
            if let expected = profile.camera {
                let source = CameraSource.allCases.first { $0.id == expected.sourceID }?.rawValue ?? expected.sourceID
                if pin?.sourceID != expected.sourceID {
                    Label("Choose \(source) and connect it in the studio.", systemImage: "exclamationmark.triangle")
                } else if let identity = expected.identity, identity != pin?.identity {
                    Label("The saved \(source) body could not be verified. Connect the saved camera or update the assignment.",
                          systemImage: "exclamationmark.triangle")
                } else if expected.identity == nil {
                    Text("\(source) · Model only. Verify the camera body before applying a scene.")
                } else {
                    Label("\(source) · Connected", systemImage: "checkmark.circle")
                }
            } else {
                Text("No camera pinned. Use lights alone or check the connected camera before recall.")
            }
            HStack {
                if let pin, pin != profile.camera {
                    Button("Use \(camera.source.rawValue)") { submit(.camera(pin)) }
                }
                if profile.camera != nil { Button("Remove camera") { submit(.camera(nil)) } }
            }
        }
    }

    private func roleRow(_ role: String) -> some View {
        let assignment = lighting.bindings[role]
        let endpoint = try? lighting.baseline.endpoint(for: role)
        let saved = assignment.flatMap { lighting.offlineName(for: $0.endpoint) }
        let value = endpoint.map(lighting.name) ?? saved.map { "\($0) · Offline" }
            ?? (assignment == nil ? "Unassigned" : "Unavailable")
        return GridRow {
            Text(role.capitalized)
            Menu {
                ForEach(lighting.endpoints) { light in
                    let from = lighting.role(for: light.id)
                    let suffix = from.map { $0 == role ? "" : " · Move from \($0.capitalized)" } ?? ""
                    Button(lighting.name(for: light) + suffix) { lighting.bind(role, to: light.id) }
                        .disabled(from == role)
                }
                if assignment != nil {
                    Divider()
                    Button("Remove assignment") { lighting.unbind(role) }
                }
            } label: {
                HStack(spacing: 8) {
                    Text(value).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down").font(.caption.bold()).accessibilityHidden(true)
                }.frame(width: 184)
            }
            .menuStyle(.button).buttonStyle(.bordered).menuIndicator(.hidden)
            .disabled(assignment == nil && lighting.endpoints.isEmpty)
            .help(value)
            .accessibilityLabel("\(role.capitalized) light")
            .accessibilityValue(value)
            if assignment?.allowsAI == true { Text("AI allowed").font(.caption) }
        }
    }
}
