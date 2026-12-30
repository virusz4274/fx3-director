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
        VStack(alignment: .leading, spacing: 10) {
            Text("Profiles remember the equipment in each setup on this Mac. Switching profiles leaves device settings unchanged.")
                .font(.callout).foregroundStyle(.secondary)
            if let message = lighting.profileProblem ?? editor.problem {
                Text(message).foregroundStyle(.orange)
            } else if locked {
                Text("Finish the current operation before changing profiles.").foregroundStyle(.secondary)
            }
            HStack(alignment: .top, spacing: 18) {
                profileList.frame(width: 215)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        cameraPanel
                        Divider()
                        Text("Light assignments").font(.headline)
                        Text("Connect lights in the studio, then assign them here. Reassigning a light clears its AI permission.")
                            .font(.callout).foregroundStyle(.secondary)
                        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                            ForEach(StudioLighting.roles, id: \.self) { role in roleRow(role) }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }.disabled(locked)
        }
        .padding()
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
            Text("Equipment profiles").font(.headline)
            ScrollView {
                ForEach(lighting.profiles) { item in
                    HStack {
                        Button { submit(.select(item.id)) } label: {
                            HStack {
                                Image(systemName: item.id == profile.id ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(item.id == profile.id ? Color.accentColor : .secondary)
                                Text(item.name).lineLimit(2).multilineTextAlignment(.leading)
                                Spacer()
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        if item.id != profile.id {
                            Button { editor.deleting = item } label: { Image(systemName: "trash") }
                                .help("Delete \(item.name)").buttonStyle(.borderless)
                        }
                    }.padding(.vertical, 5)
                }
            }
            Divider()
            if let operation = editor.operation {
                Text("\(operation.rawValue) profile").font(.headline)
                TextField("Profile name", text: $editor.name)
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
                    Button("Save") {
                        switch operation {
                        case .create: submit(.create(editor.name, camera: editor.includeCamera ? pin : nil))
                        case .duplicate: submit(.duplicate(editor.name))
                        case .rename: submit(.rename(editor.name))
                        }
                    }.disabled(editor.includeCamera && (pin == nil || pin != editor.preferredCamera))
                }
            } else {
                HStack {
                    Button("New") { begin(.create) }
                    Button("Duplicate") { begin(.duplicate) }
                    Button("Rename") { begin(.rename) }
                }.controlSize(.small)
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

    private var cameraPanel: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Camera").font(.headline)
            if let expected = profile.camera {
                let source = CameraSource.allCases.first { $0.id == expected.sourceID }?.rawValue ?? expected.sourceID
                if pin?.sourceID != expected.sourceID {
                    Text("Choose \(source) and connect it in the studio.").foregroundStyle(.orange)
                } else if let identity = expected.identity, identity != pin?.identity {
                    Text("The saved \(source) body could not be verified. Connect the saved camera or update the assignment.")
                        .foregroundStyle(.orange)
                } else if expected.identity == nil {
                    Text("\(source) · Model only. Verify the camera body before applying a scene.")
                } else {
                    Text("\(source) · Connected")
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
        return GridRow {
            Text(role.capitalized)
            Menu(endpoint.map(lighting.name) ?? (assignment == nil ? "Unassigned" : "Unavailable")) {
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
            }
            .disabled(assignment == nil && lighting.endpoints.isEmpty)
            .frame(maxWidth: .infinity)
            if assignment?.allowsAI == true { Text("AI allowed").font(.caption) }
        }
    }
}
