import StudioCore
import SwiftUI

@MainActor private final class LightSetup: ObservableObject {
    @Published var showing = false
    @Published var removing: SavedWLED?
}

extension StudioLighting {
    /// Only the command-line simulator has an entirely in-memory lighting rig.
    func prepareDemoLights() async {
        guard demo, ledlyd.lamps.isEmpty else { return }
        for device in DemoLEDLYD.devices.prefix(2) {
            await ledlyd.scan()
            await ledlyd.add(device)
        }
    }
}

@MainActor struct ReconnectSavedLightsButton: View {
    @ObservedObject var lighting: StudioLighting
    let locked: Bool
    var minimumCount = 1

    var body: some View {
        let count = lighting.offlineSavedLightCount
        if lighting.reconnectingSavedLights {
            HStack {
                ProgressView().controlSize(.small)
                Text("Reconnecting lights…")
            }
        } else if count >= minimumCount {
            Button { Task { await lighting.reconnectSavedLights() } } label: {
                Label(count == 1 ? "Reconnect saved light" : "Reconnect saved lights (\(count))",
                      systemImage: "arrow.clockwise")
            }
            .labelStyle(.titleAndIcon)
            .disabled(locked || !lighting.canReconnectSavedLights)
            .help("Read the current settings of saved LEDLYD and WLED lights without changing them")
        }
    }
}

/// Manual adjustments share the same devices, readings and role assignments as scene recall.
@MainActor struct StudioLightsRow: View {
    @ObservedObject var lighting: StudioLighting
    var locked: Bool
    @Binding var address: String
    @Environment(\.openWindow) private var openWindow
    @StateObject private var setup = LightSetup()

    var body: some View {
        let endpoints = lighting.endpoints
        let profileWarning = lighting.profileFreshnessProblem
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Lights").font(.title2.bold())
                    Spacer()
                    Button {
                        if !lighting.demo { lighting.ledlyd.showingDiscovery = true }
                        openWindow(id: "ledlyd")
                    } label: {
                        Label(lighting.demo ? "Demo lights" : "Add LEDLYD light", systemImage: "plus")
                    }
                    .labelStyle(.titleAndIcon)
                    .help("Open LEDLYD Integration to find and manage lights")
                }
                Text(lighting.activeProfile.name + (lighting.demo ? " · Simulated lights" : ""))
                    .foregroundStyle(Color.primary.opacity(0.76))
                ReconnectSavedLightsButton(lighting: lighting, locked: locked, minimumCount: 2)
            }
            if lighting.canRestore {
                Button("Restore lights") { Task { await lighting.restore() } }
                    .help("Reapply confirmed values from before the last lighting scene")
                    .disabled(locked)
            }
            if !lighting.status.isEmpty && lighting.status != profileWarning && lighting.status != lighting.wledStorageProblem {
                Text(lighting.status).font(.callout).textSelection(.enabled)
            }
            if let profileWarning {
                Label(profileWarning, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if let problem = lighting.wledStorageProblem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if let problem = lighting.ledlyd.storageProblem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if endpoints.isEmpty && lighting.ledlyd.lamps.isEmpty && lighting.savedWLED.isEmpty {
                Divider()
                Text(lighting.demo ? "Open Demo lights to try a white key light and a colour backlight." :
                    "Choose Add LEDLYD light, then Find lamps. You can adjust the light here and save it with your setup.")
                    .foregroundStyle(Color.primary.opacity(0.76))
            }
            if !endpoints.isEmpty {
                if locked || lighting.isLocked() {
                    Label("Light adjustments are locked.", systemImage: "lock")
                        .font(.callout)
                } else {
                    Label(lighting.demo ? "Changes apply to simulated lights only." : "Changes apply to the lights immediately.",
                          systemImage: "slider.horizontal.3")
                        .font(.callout)
                }
            }
            ForEach(endpoints) { endpoint in
                Divider()
                controls(for: endpoint)
            }
            ForEach(lighting.ledlyd.lamps.filter { $0.reading == nil }) { lamp in
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(lighting.lampName(lamp)).font(.headline)
                        Spacer()
                        if let id = lighting.savedLampID(lamp), let role = lighting.role(for: id) {
                            Text(role.capitalized).foregroundStyle(.secondary)
                        }
                    }
                    if lamp.phase == .idle && lighting.ledlyd.isSaved(lamp) {
                        HStack {
                            Text("Disconnected").foregroundStyle(.secondary)
                            Spacer()
                            Button("Reconnect") { lighting.ledlyd.reconnect(lamp) }
                                .disabled(locked || lighting.isLocked() || lighting.reconnectingSavedLights || lighting.ledlyd.storageProblem != nil)
                        }
                    } else if lamp.error == nil {
                        Text(lamp.phase == .reconnecting ? "Reconnecting…" : "Waiting for a reading…")
                    }
                    if let error = lamp.error {
                        Label(error, systemImage: "exclamationmark.triangle")
                    }
                }
            }
            ForEach(lighting.offlineWLED) { item in
                Divider()
                HStack {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(item.label).font(.headline)
                        Text("Disconnected").foregroundStyle(.secondary)
                    }
                    Spacer()
                    reconnectButton(item)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                Button { openWindow(id: "ledlyd") } label: {
                    Label("LEDLYD Integration", systemImage: "lightbulb")
                }.buttonStyle(.link)
                if !lighting.demo {
                    Button("WLED controllers…") { setup.showing = true }
                        .popover(isPresented: $setup.showing) { wledSetup }
                    Group {
                        switch lighting.amaran.state {
                        case .ready: Text("amaran Desktop connected")
                        case .notInstalled, .notRunning: Text("amaran Desktop offline")
                        case .noLights: Text("No amaran lights")
                        case .problem(let message): Text(message)
                        }
                    }.font(.callout).foregroundStyle(Color.primary.opacity(0.76))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func reconnectButton(_ item: SavedWLED) -> some View {
        Button("Reconnect") { Task { await lighting.reconnectWLED(item) } }
            .disabled(lighting.connecting || lighting.reconnectingSavedLights || locked || lighting.isLocked() || lighting.wledStorageProblem != nil)
            .help("Check the saved WLED controller at \(item.address)")
    }

    private var wledSetup: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("WLED on a trusted local network").font(.headline)
            Text("Use a private IPv4 address. Turn off outgoing sync, realtime input, playlists and effects. Reconnect after layout changes.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            HStack {
                TextField("Controller address", text: $address)
                Button("Connect") {
                    let target = address.trimmingCharacters(in: .whitespaces)
                    Task { await lighting.connectWLED(address: target) }
                }.disabled(!lighting.canConnectWLED || lighting.connecting || lighting.reconnectingSavedLights ||
                           address.trimmingCharacters(in: .whitespaces).isEmpty ||
                           locked || lighting.isLocked())
            }
            if let problem = lighting.wledStorageProblem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else {
                Text("Verified addresses stay on this Mac. Reconnect when you’re on the same trusted network.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(lighting.offlineWLED) { item in
                HStack {
                    VStack(alignment: .leading) {
                        Text(item.label)
                        Text(item.address).font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    reconnectButton(item)
                    Button("Remove") { setup.removing = item }
                        .disabled(lighting.connecting || locked || lighting.isLocked() || lighting.wledStorageProblem != nil)
                }
            }
            ForEach(lighting.wled) { controller in
                VStack(alignment: .leading) {
                    Text(controller.endpoints.first.map(lighting.name) ?? "WLED offline")
                    Text(controller.firmware ?? "").foregroundStyle(Color.primary.opacity(0.76))
                    HStack {
                        Button("Refresh") {
                            Task {
                                do { try await controller.refresh(); lighting.status = "Refreshed WLED." }
                                catch { lighting.status = error.localizedDescription }
                            }
                        }
                        Button("Disconnect") { lighting.disconnect(controller) }
                    }
                }
            }
            if !lighting.status.isEmpty && lighting.status != lighting.wledStorageProblem {
                Text(lighting.status).font(.caption)
            }
        }.frame(width: 390).padding(16)
        .confirmationDialog("Remove the saved WLED controller?", isPresented: Binding(
            get: { setup.removing != nil }, set: { if !$0 { setup.removing = nil } }
        ), presenting: setup.removing) { item in
            Button("Remove controller", role: .destructive) { lighting.removeWLED(item) }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text("This removes \(item.address) from the list. Scenes and equipment assignments stay on this Mac.")
        }
    }

    private func controls(for endpoint: LightEndpoint) -> some View {
        let role = lighting.role(for: endpoint.id)
        let lamp = lighting.ledlyd.lamps.first { $0.endpoint?.id == endpoint.id }
        let name = lighting.demo ? endpoint.name : lighting.name(for: endpoint)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if let setting = lamp?.reading?.setting {
                    Circle().fill(setting.swatch).frame(width: 12, height: 12)
                        .overlay { Circle().stroke(.primary.opacity(0.25)) }
                        .frame(width: 14)
                        .accessibilityHidden(true)
                }
                Text(name).font(.headline).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                roleMenu(endpoint, role: role)
                    .fixedSize()
                    .disabled(locked || !lighting.canEditProfiles)
            }
            if let lamp, let reading = lamp.reading {
                HStack(spacing: 8) {
                    Image(systemName: lamp.phase == .ready ? "checkmark.circle.fill" : "arrow.triangle.2.circlepath")
                        .foregroundStyle(lamp.phase == .ready ? Color.green : Color.secondary)
                        .frame(width: 14)
                        .accessibilityHidden(true)
                    Text("\(lampState(lamp)) · \(reading.setting.label)").monospacedDigit()
                        .foregroundStyle(Color.primary.opacity(0.76))
                }.font(.callout)
                LEDLYDAdjustments(lamp: lamp, compact: true)
                    .disabled(locked || lighting.isLocked())
                if let problem = lamp.minimumProblem {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout)
                }
                if let error = lamp.error {
                    Label(error, systemImage: "exclamationmark.triangle").font(.callout)
                }
            } else {
                Text(endpoint.reading.summary).font(.callout).monospacedDigit().foregroundStyle(Color.primary.opacity(0.76))
                if let reason = endpoint.blocked {
                    Label(reason, systemImage: "lock").font(.callout)
                } else {
                    providerControls(endpoint).disabled(locked || lighting.isLocked())
                }
            }
            // Keep the opt-out visible while a Bluetooth command is pending.
            if endpoint.blocked == nil || lamp != nil || role != nil {
                Toggle("Allow AI adjustments", isOn: Binding(
                    get: { lighting.activeProfile.allowsAI(for: endpoint.id) },
                    set: { lighting.allowAI($0, for: endpoint.id) }))
                    .disabled(!lighting.canToggleAI(for: endpoint.id))
                    .help("Let the Director adjust this light when you ask for a look or direction.")
                    .font(.callout)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(name)
    }

    private func lampState(_ lamp: LEDLYDController) -> String {
        switch lamp.phase {
        case .ready: return lamp.usingLampReading ? "From light" : "Synced"
        case .updating: return "Updating · Last reading"
        default: return "Last reading"
        }
    }

    private func roleMenu(_ endpoint: LightEndpoint, role: String?) -> some View {
        Menu {
            ForEach(StudioLighting.roles, id: \.self) { value in
                let occupied = lighting.bindings[value] != nil && role != value
                Button((occupied ? "Reassign " : "") + value.capitalized) {
                    lighting.bind(value, to: endpoint.id)
                }.disabled(role == value)
            }
            if role != nil {
                Divider()
                Button("Remove assignment") { lighting.bind(nil, to: endpoint.id) }
            }
        } label: {
            HStack(spacing: 6) {
                Text(role?.capitalized ?? "Assign role").lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down").font(.caption.bold()).accessibilityHidden(true)
            }.frame(width: 96)
        }
        .menuStyle(.button).buttonStyle(.bordered).menuIndicator(.hidden)
        .accessibilityLabel("Assign role")
        .accessibilityValue(role?.capitalized ?? "Unassigned")
    }

    private func providerControls(_ endpoint: LightEndpoint) -> some View {
        let c = endpoint.capabilities
        let reading = endpoint.reading
        func send(_ patch: LightPatch) { Task { await lighting.edit(patch, on: endpoint) } }
        return VStack(alignment: .leading, spacing: 8) {
            if c.power {
                Toggle("Power", isOn: Binding(
                    get: { reading.power ?? false }, set: { send(.init(power: $0)) }
                )).toggleStyle(.switch)
            }
            if let levels = c.intensity {
                Menu("Brightness") {
                    ForEach([1, 5, 10, 15, 20, 30, 35, 40, 50, 60, 80, 100], id: \.self) { level in
                        if levels.contains(Double(level)) {
                            Button("\(level)%") { send(.init(brightness: Double(level))) }
                        }
                    }
                }
            }
            if c.kelvin != nil || c.hue != nil || c.rgb {
                Menu("Colour") {
                    if let range = c.kelvin {
                        ForEach([2700, 3200, 3600, 4000, 4500, 5000, 5500, 5600, 6500].filter(range.contains), id: \.self) { k in
                            Button("\(String(k)) K") { send(.init(colour: .white(k))) }
                        }
                    }
                    if c.hue != nil {
                        Divider()
                        ForEach([("Amber", 30), ("Red", 0), ("Magenta", 310), ("Blue", 230), ("Teal", 185)], id: \.0) { name, hue in
                            Button(name) { send(.init(colour: .hsi(hue: hue, saturation: 80))) }
                        }
                    }
                    if c.rgb {
                        Button("Red") { send(.init(colour: .rgb(255, 0, 0))) }
                        Button("Blue") { send(.init(colour: .rgb(0, 0, 255))) }
                        Button("Teal") { send(.init(colour: .rgb(0, 160, 170))) }
                        Button("Amber") { send(.init(colour: .rgb(255, 135, 0))) }
                        Button("White") { send(.init(colour: .rgb(255, 255, 255))) }
                    }
                }
            }
        }
    }
}
