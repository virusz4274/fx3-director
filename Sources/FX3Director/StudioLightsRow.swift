import StudioCore
import SwiftUI

@MainActor private final class LightSetup: ObservableObject {
    @Published var showing = false
    @Published var address = ""
}

/// A thin compatibility surface for the existing studio. Provider controls
/// are generated from capabilities, including lamps with no power operation.
@MainActor struct StudioLightsRow: View {
    @ObservedObject var lighting: StudioLighting
    var locked: Bool
    @Environment(\.openWindow) private var openWindow
    @StateObject private var setup = LightSetup()

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Button { openWindow(id: "ledlyd") } label: {
                    Label("LEDLYD Integration", systemImage: "lightbulb")
                }
                if !lighting.demo {
                    Button("WLED…") { setup.showing = true }
                        .popover(isPresented: $setup.showing) { wledSetup }
                    Group {
                        switch lighting.amaran.state {
                        case .ready: EmptyView()
                        case .notInstalled, .notRunning: Text("amaran Desktop offline")
                        case .noLights: Text("No amaran lights")
                        case .problem(let message): Text(message)
                        }
                    }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if lighting.canRestore {
                    Button("Restore lights") { Task { await lighting.restore() } }
                        .help("Reapply confirmed values from before the last lighting scene")
                        .disabled(locked)
                }
            }
            if !lighting.endpoints.isEmpty {
                ScrollView {
                    ForEach(lighting.endpoints) { endpoint in
                        controls(for: endpoint)
                    }
                }.frame(height: min(112, CGFloat(lighting.endpoints.count * 34)))
                    .disabled(locked || lighting.isLocked())
            }
            if !lighting.status.isEmpty {
                Text(lighting.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
    }

    private var wledSetup: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("WLED on a trusted local network").font(.headline)
            Text("Use a private IPv4 address. Turn off outgoing sync, realtime input, playlists and effects. Reconnect after layout changes.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            HStack {
                TextField("Controller address", text: $setup.address)
                Button("Connect") {
                    Task { await lighting.connectWLED(address: setup.address.trimmingCharacters(in: .whitespaces)) }
                }.disabled(lighting.connecting || setup.address.isEmpty || locked)
            }
            ForEach(lighting.wled) { controller in
                HStack {
                    Text(controller.endpoints.first.map(lighting.name) ?? "WLED offline")
                    Text(controller.firmware ?? "").foregroundStyle(.secondary)
                    Spacer()
                    Button("Refresh") {
                        Task {
                            do { try await controller.refresh(); lighting.status = "Refreshed WLED." }
                            catch { lighting.status = error.localizedDescription }
                        }
                    }
                    Button("Disconnect") { lighting.disconnect(controller) }
                }
            }
            Text(lighting.status).font(.caption)
        }.frame(width: 390).padding()
    }

    private func controls(for endpoint: LightEndpoint) -> some View {
        let role = lighting.role(for: endpoint.id)
        let c = endpoint.capabilities
        let reading = endpoint.reading
        func send(_ patch: LightPatch) { Task { await lighting.edit(patch, on: endpoint) } }
        return HStack {
            if c.power {
                Toggle(lighting.name(for: endpoint), isOn: Binding(
                    get: { reading.power ?? false }, set: { send(.init(power: $0)) }
                )).disabled(endpoint.blocked != nil)
            } else { Text(lighting.name(for: endpoint)) }
            Spacer()
            Menu(role?.capitalized ?? "Role") {
                ForEach(StudioLighting.roles, id: \.self) { value in
                    let occupied = lighting.bindings[value] != nil && role != value
                    Button((occupied ? "Reassign " : "") + value.capitalized) {
                        lighting.bind(value, to: endpoint.id)
                    }
                }
                if let role {
                    Divider()
                    Toggle("Allow AI adjustments", isOn: Binding(
                        get: { lighting.bindings[role]?.allowsAI ?? false },
                        set: { lighting.allowAI($0, for: role) }))
                    Button("Remove assignment") { lighting.bind(nil, to: endpoint.id) }
                }
            }.fixedSize()
            if let reason = endpoint.blocked {
                Image(systemName: "lock.fill").help(reason)
            } else {
                if let levels = c.intensity {
                    Menu(reading.brightness.map { "\(Int($0.rounded()))%" } ?? "Level") {
                        ForEach([1, 5, 10, 15, 20, 30, 35, 40, 50, 60, 80, 100], id: \.self) { level in
                            if levels.contains(Double(level)) {
                                Button("\(level)%") { send(.init(brightness: Double(level))) }
                            }
                        }
                    }.fixedSize()
                }
                if c.kelvin != nil || c.hue != nil || c.rgb {
                    Menu(colourLabel(reading.colour)) {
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
                    }.fixedSize()
                }
            }
        }.lineLimit(1).frame(height: 26).help(endpoint.blocked ?? lighting.name(for: endpoint))
    }

    private func colourLabel(_ colour: LightColour?) -> String {
        switch colour {
        case .white(let k): return "\(k) K"
        case .rgb, .rgbw: return "RGB"
        default: return "Colour"
        }
    }
}
