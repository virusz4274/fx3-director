import SwiftUI

/// A light-only launch never creates the camera, director, microphone or OBS session.
struct LEDLYDApp: App {
    var body: some Scene { LEDLYDWindow() }
}

struct LEDLYDWindow: Scene {
    var lighting: StudioLighting? = nil
    var camera: Camera? = nil
    var body: some Scene {
        Window("LEDLYD Integration", id: "ledlyd") {
            if let camera, let lighting {
                StudioLEDLYD(camera: camera, lighting: lighting)
            } else {
                LEDLYDPanel(lighting: nil).onAppear {
                    NSApp.setActivationPolicy(.regular)
                    NSApp.activate()
                    Tests.snapshotIfAsked()
                }
            }
        }
        .windowResizability(.contentSize)
    }
}

/// A camera rehearsal can run while real lamps remain connected in the studio.
private struct StudioLEDLYD: View {
    @ObservedObject var camera: Camera
    let lighting: StudioLighting

    var body: some View {
        if camera.demo && !lighting.demo {
            VStack(spacing: 12) {
                Text("Leave the camera demo to manage saved lights.")
                Button("Disconnect all LEDLYD lights") { lighting.ledlyd.disconnectAll() }
            }.padding(22)
        } else {
            LEDLYDPanel(lighting: lighting)
        }
    }
}

@MainActor final class DemoLEDLYD: LEDLYDTransport {
    static let devices = ["Key light", "Backlight", "Fill light"].map { LEDLYDDevice(id: UUID(), name: $0) }
    private var report: [UInt8] = []
    var onDisconnect: ((String) -> Void)?
    func scan() async throws -> [LEDLYDDevice] { Self.devices }
    func connect(_ device: LEDLYDDevice) async throws {
        switch device {
        case Self.devices[0]: report = [1, 1, 60, 55, 0, 0, 100, 1, 0, 0]
        case Self.devices[1]: report = [2, 1, 45, 46, 24, 1, 80, 1, 0, 0]
        default: report = [1, 1, 25, 46, 0, 0, 100, 1, 0, 0]
        }
    }
    func read() async throws -> [UInt8] { report }
    func write(_ bytes: [UInt8]) async throws { report = bytes }
    func disconnect() {}
}

@MainActor private struct LEDLYDPanel: View {
    @StateObject private var real: LEDLYDRig
    @StateObject private var simulation: LEDLYDRig
    private let demoOnly: Bool
    private let ownsSession: Bool

    init(lighting: StudioLighting?) {
        let demo = lighting?.demo ?? StudioStorage.offline
        demoOnly = demo
        ownsSession = lighting == nil
        _real = StateObject(wrappedValue: lighting?.ledlyd ?? LEDLYDRig(defaults: demo ? nil : .standard) {
            LEDLYDController(makeTransport: { LEDLYDBluetooth() }, defaults: demo ? nil : .standard)
        })
        if let lighting, lighting.demo {
            _simulation = StateObject(wrappedValue: lighting.ledlyd)
        } else {
            _simulation = StateObject(wrappedValue: LEDLYDRig {
                LEDLYDController(makeTransport: { DemoLEDLYD() })
            })
        }
    }

    var body: some View {
        let demo = demoOnly || !simulation.lamps.isEmpty
        let rig = demo ? simulation : real
        VStack {
            LEDLYDWorkspace(rig: rig, scanner: rig.scanner, demo: demo, tryDemo: tryDemo)
                .id(demo)
        }
        .onAppear { if demoOnly && simulation.lamps.isEmpty { tryDemo() } }
        .onDisappear {
            real.cancelScan()
            simulation.cancelScan()
            if ownsSession { real.disconnectAll() }
            if ownsSession || !demoOnly { simulation.disconnectAll() }
        }
    }

    private func tryDemo() {
        guard real.lamps.allSatisfy({ $0.phase == .idle }) else { return }
        real.cancelScan()
        Task {
            for device in DemoLEDLYD.devices.prefix(2) {
                await simulation.scan()
                await simulation.add(device)
            }
        }
    }
}

@MainActor private struct LEDLYDWorkspace: View {
    @ObservedObject var rig: LEDLYDRig
    @ObservedObject var scanner: LEDLYDController
    let demo: Bool
    let tryDemo: () -> Void
    @StateObject private var library: LEDLYDPresets

    init(rig: LEDLYDRig, scanner: LEDLYDController, demo: Bool, tryDemo: @escaping () -> Void) {
        self.rig = rig
        self.scanner = scanner
        self.demo = demo
        self.tryDemo = tryDemo
        _library = StateObject(wrappedValue: rig.library ?? LEDLYDPresets(defaults: nil))
    }

    var body: some View {
        if rig.lamps.isEmpty {
            discovery.padding(22).frame(width: 440).fixedSize(horizontal: false, vertical: true)
        } else {
            HStack(spacing: 0) {
                sidebar
                Divider()
                ScrollView {
                    Group {
                        if rig.showingDiscovery || scanner.phase != .idle || scanner.error != nil {
                            discovery
                        } else if let lamp = rig.selected {
                            LEDLYDControls(lamp: lamp, library: library, rig: rig)
                                .id(lamp.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                }.frame(width: 478)
            }
            .frame(height: 560)
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Lights").font(.title2.bold())
                Spacer()
                if demo { Text("Demo").foregroundStyle(.secondary).font(.callout.weight(.medium)) }
            }.frame(minHeight: 24)
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(rig.lamps) { lamp in
                        Button {
                            rig.cancelScan()
                            rig.selectedID = lamp.id
                        } label: {
                            LEDLYDRow(lamp: lamp, name: library.name(for: lamp.device),
                                      selected: !rig.showingDiscovery && rig.selectedID == lamp.id && scanner.phase == .idle && scanner.error == nil)
                        }.buttonStyle(.plain)
                    }
                }
            }
            Button { Task { await rig.scan() } } label: {
                Label("Add light", systemImage: "plus").frame(maxWidth: .infinity)
            }.labelStyle(.titleAndIcon).controlSize(.large).disabled(scanner.phase != .idle)
            if demo { Text("Simulated lights only").font(.caption).foregroundStyle(.secondary) }
            if !demo && rig.lamps.allSatisfy({ $0.phase == .idle }) {
                Button("Try demo", action: tryDemo).buttonStyle(.link)
            }
            Button(demo ? "End demo" : "Disconnect all") { rig.disconnectAll() }
                .buttonStyle(.link)
                .disabled(!demo && scanner.phase == .idle && rig.lamps.allSatisfy { $0.phase == .idle })
        }
        .padding(16).frame(width: 226).background(.regularMaterial)
    }

    private var discovery: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(rig.lamps.isEmpty ? "Connect a light" : "Add a light", systemImage: "lightbulb")
                .font(.title2.weight(.semibold))
            if !demo {
                Text("Choose white (CCT) or colour (HSI) on the light. Disconnect the phone app and any other controller for that light.")
                    .foregroundStyle(.secondary).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                if let problem = rig.storageProblem {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                } else {
                    Text("This Mac remembers each light after its first reading.").font(.callout)
                }
            }
            switch scanner.phase {
            case .choosing:
                if rig.available.isEmpty {
                    Text("All lights found are already listed.")
                } else {
                    ScrollView {
                        VStack(spacing: 6) {
                            ForEach(rig.available) { device in
                                Button { Task { await rig.add(device) } } label: {
                                    HStack {
                                        Text(library.name(for: device)).lineLimit(1)
                                        Spacer()
                                        if library.name(for: device) != device.name {
                                            Text(device.name).font(.caption).foregroundStyle(.secondary)
                                        }
                                        Image(systemName: "chevron.right")
                                    }.padding(6).contentShape(Rectangle())
                                }.help(device.name)
                            }
                        }
                    }.frame(height: min(170, CGFloat(rig.available.count) * 40))
                }
                HStack {
                    Button("Search again") { Task { await rig.scan() } }
                    Button("Cancel") { rig.cancelScan() }
                }
            case .scanning:
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Searching for lights…")
                    Spacer()
                    Button("Cancel") { rig.cancelScan() }
                }
            default:
                if let error = scanner.error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                HStack {
                    if !demo {
                        Button("Find lamps") { Task { await rig.scan() } }.buttonStyle(.borderedProminent)
                    }
                    if rig.lamps.isEmpty {
                        Button("Try demo", action: tryDemo)
                    } else {
                        Button("Cancel") { rig.cancelScan() }
                    }
                }.controlSize(.large)
            }
        }
    }
}

extension LEDLYDSetting {
    var swatch: Color {
        if let hue, let saturation {
            return Color(hue: Double(hue) / 360, saturation: Double(saturation) / 100, brightness: 1)
        }
        return (kelvin ?? 0) < 5000 ? .orange : .white
    }
}

@MainActor private struct LEDLYDRow: View {
    @ObservedObject var lamp: LEDLYDController
    let name: String
    let selected: Bool

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(lamp.reading?.setting.swatch ?? .secondary).frame(width: 12, height: 12)
                .overlay { Circle().stroke(.primary.opacity(0.25)) }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.headline).lineLimit(1).truncationMode(.middle)
                Group {
                    switch lamp.phase {
                    case .connecting: Text("Connecting…")
                    case .reconnecting: Text("Reconnecting…")
                    case .updating: Text("Updating…")
                    case .idle: Text("Disconnected").foregroundStyle(lamp.error == nil ? Color.secondary : .orange)
                    default: Text(lamp.reading?.setting.label ?? "Reading…")
                    }
                }.font(.caption).monospacedDigit().foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            }
            Spacer(minLength: 0)
        }
        .padding(10).background(selected ? Color.accentColor.opacity(0.28) : .clear, in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle()).help(lamp.device?.name ?? name)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

@MainActor private final class LampRemoval: ObservableObject {
    @Published var confirming = false
}

@MainActor private struct LEDLYDControls: View {
    @ObservedObject var lamp: LEDLYDController
    @ObservedObject var library: LEDLYDPresets
    @ObservedObject var rig: LEDLYDRig
    @StateObject private var removal = LampRemoval()

    var body: some View {
        let saved = rig.isSaved(lamp)
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    if let device = lamp.device {
                        TextField("Light name", text: library.nickname(for: device))
                            .textFieldStyle(.plain).font(.title2.bold())
                            .disabled(library.namesProblem != nil)
                            .help("Give this light a name, such as Key or Backlight")
                    }
                    Spacer(minLength: 0)
                    if lamp.phase == .idle {
                        Button("Remove") {
                            if saved { removal.confirming = true } else { rig.remove(lamp) }
                        }
                        .disabled(saved && rig.storageProblem != nil)
                        .confirmationDialog("Remove this light from the saved list?", isPresented: $removal.confirming) {
                            Button("Remove light", role: .destructive) { rig.remove(lamp) }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("Presets, names and equipment profile assignments stay on this Mac.")
                        }
                    } else {
                        Button("Disconnect") { rig.disconnect(lamp) }
                    }
                }
                if let device = lamp.device {
                    HStack {
                        Label(library.name(for: device) == device.name ? "Click the name to edit" : device.name,
                              systemImage: "pencil")
                        Spacer()
                        if saved && rig.storageProblem == nil && lamp.reading != nil {
                            Label("Saved on this Mac", systemImage: "checkmark.circle")
                        }
                    }.font(.caption).foregroundStyle(.secondary)
                }
            }
            if let problem = rig.storageProblem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if let problem = library.namesProblem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if let problem = library.presetsProblem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if let reading = lamp.reading {
                controls(reading)
            } else if saved && rig.storageProblem == nil && lamp.phase == .idle {
                Label("Saved on this Mac · Disconnected", systemImage: "lightbulb")
                    .font(.headline)
                Text("Turn on the light and disconnect any other controller. Reconnect to read its current settings.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Reconnect") { rig.reconnect(lamp) }
                    .buttonStyle(.borderedProminent).disabled(lamp.isLocked())
            } else if lamp.phase == .connecting {
                ProgressView("Reading the light…").controlSize(.small)
            } else if lamp.phase == .reconnecting {
                ProgressView("Reconnecting to this light…").controlSize(.small)
            }
            if let error = lamp.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                if saved && rig.storageProblem == nil && lamp.phase == .idle {
                    Text("If the light is still unavailable, use Add light to search again.").font(.callout)
                } else if !saved && lamp.canReconnect {
                    Button("Reconnect", action: lamp.retryConnection).buttonStyle(.borderedProminent)
                }
            }
            if lamp.reading != nil && lamp.error == nil {
                let limited = !lamp.target.isHSI && lamp.kelvinRange != LEDLYDSetting.whiteTemperatures
                if limited {
                    HStack {
                        let title = lamp.minimumIsSaved ? "Saved minimum" : "Temporary minimum"
                        Label("\(title) · \(String(lamp.kelvinRange.lowerBound)) K", systemImage: "thermometer.low")
                        Spacer()
                        Button("Reset range", action: lamp.resetTemperatureRange)
                            .buttonStyle(.link).disabled(lamp.phase != .ready)
                            .help("Restore the full temperature slider without changing the light")
                    }.font(.callout)
                }
                if let problem = lamp.minimumProblem {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                } else if lamp.phase == .ready, let minimum = lamp.suggestedMinimum {
                    Button("Use \(String(minimum)) K as minimum for this light", action: lamp.useReportedMinimum)
                        .buttonStyle(.link).font(.callout)
                        .help("Remember the current reading as this light’s slider minimum without changing the light")
                } else if !limited {
                    Label("Live adjustments affect only the selected light.", systemImage: "bolt.fill")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder private func controls(_ reading: LEDLYDReport) -> some View {
        let editable = !lamp.isLocked() && (lamp.phase == .ready || lamp.phase == .updating)
        VStack(alignment: .leading, spacing: 4) {
            Text("Last reading").font(.callout).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Text(reading.setting.label).font(.title2.weight(.medium)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.75)
                Spacer(minLength: 0)
                syncStatus.font(.callout).fixedSize()
                Button { Task { await lamp.refresh() } } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(lamp.phase != .ready)
                .help("Read the light again")
                .accessibilityLabel("Refresh reading")
            }
        }
        Divider()
        LEDLYDAdjustments(lamp: lamp)
        Divider()
        LEDLYDPresetRow(lamp: lamp, presets: library).disabled(!editable)
    }

    @ViewBuilder private var syncStatus: some View {
        switch lamp.phase {
        case .updating: Label("Updating…", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(.orange)
        case .refreshing: Text("Reading…").foregroundStyle(.secondary)
        case .ready:
            if lamp.kelvinRange != LEDLYDSetting.whiteTemperatures && lamp.reading?.setting.kelvin == lamp.kelvinRange.lowerBound {
                Label("At minimum", systemImage: "thermometer.low")
            } else if lamp.usingLampReading {
                Label("From light", systemImage: "lightbulb")
                    .help("The controls show the light’s latest reading. You can keep adjusting.")
            } else {
                Label { Text("Synced") } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
            }
        default: EmptyView()
        }
    }
}

/// Both windows observe the same target and use the controller's coalesced live edits.
@MainActor struct LEDLYDAdjustments: View {
    @ObservedObject var lamp: LEDLYDController
    var compact = false
    @Environment(\.isEnabled) private var isEnabled

    private var editable: Bool {
        !lamp.isLocked() && lamp.sceneAllowed == nil && (lamp.phase == .ready || lamp.phase == .updating)
    }

    var body: some View {
        let target = Binding(get: { lamp.target }, set: { lamp.adjust($0) })
        VStack(alignment: .leading, spacing: compact ? 8 : 13) {
            if lamp.supportsColour && lamp.supportsWhite {
                HStack(spacing: 8) {
                    heading("Mode", icon: "circle.lefthalf.filled").accessibilityHidden(true)
                    Spacer(minLength: 0)
                    Picker("Mode", selection: Binding(get: { lamp.target.isHSI }, set: { lamp.selectColour($0) })) {
                        Text("White").tag(false)
                        Text("Colour · HSI").tag(true)
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                }
            }
            adjustment("Brightness", icon: "sun.max", value: target.brightness, range: 1...100, step: 1, unit: "%")
            if lamp.target.isHSI {
                colourControls
            } else {
                adjustment("Colour temperature", icon: "thermometer.medium", value: field(\.kelvin),
                           range: lamp.kelvinRange, step: 100, unit: " K", spectrum: [.orange, .white, .blue])
                if !compact {
                    HStack {
                        ForEach([3200, 4600, 5200, 5500, 6000], id: \.self) { k in
                            Button { target.wrappedValue.kelvin = k } label: {
                                Text("\(String(k)) K").font(.callout).frame(maxWidth: .infinity)
                            }.tint(lamp.target.kelvin == k ? .accentColor : nil)
                        }
                    }
                }
            }
        }.disabled(!editable)
    }

    private func field(_ key: WritableKeyPath<LEDLYDSetting, Int?>) -> Binding<Int> {
        Binding(get: { lamp.target[keyPath: key] ?? 0 }, set: { value in
            var edit = lamp.target
            guard edit[keyPath: key] != nil else { return }
            edit[keyPath: key] = value
            lamp.adjust(edit)
        })
    }

    @ViewBuilder private var colourControls: some View {
        adjustment("Hue", icon: "paintpalette", value: field(\.hue), range: 0...360, step: 1, unit: "°",
                   spectrum: [.red, .yellow, .green, .cyan, .blue, .purple, .red])
        adjustment("Saturation", icon: "drop", value: field(\.saturation), range: 0...100, step: 1, unit: "%",
                   spectrum: [.gray, lamp.target.swatch])
        if !compact { colourPresets }
    }

    private var colourPresets: some View {
        HStack {
            ForEach([0, 30, 55, 120, 180, 210, 240, 280, 320], id: \.self) { hue in
                Button {
                    lamp.adjust(.init(brightness: lamp.target.brightness, hue: hue, saturation: 100))
                } label: {
                    Circle().fill(Color(hue: Double(hue) / 360, saturation: 1, brightness: 1))
                        .frame(width: 24, height: 24)
                        .overlay {
                            if lamp.target.hue == hue && lamp.target.saturation == 100 {
                                Circle().stroke(.primary, lineWidth: 1.5).padding(-3)
                            }
                        }
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.plain).accessibilityLabel("Hue \(hue) degrees, full saturation")
                .help("\(hue)° · 100% saturation")
            }
        }.padding(.vertical, 3)
    }

    private func heading(_ title: String, icon: String) -> some View {
        HStack(spacing: 8) {
            if !compact { Image(systemName: icon).frame(width: 16).accessibilityHidden(true) }
            Text(title)
        }
    }

    private func adjustment(_ title: String, icon: String, value: Binding<Int>,
                            range: ClosedRange<Int>, step: Int, unit: String, spectrum: [Color]? = nil) -> some View {
        // Snap to the protocol's units without drawing a tick for every percentage.
        let slider = Binding<Double>(get: { Double(value.wrappedValue) }, set: {
            value.wrappedValue = Int(($0 / Double(step)).rounded()) * step
        })
        return VStack(spacing: 4) {
            HStack(spacing: 8) {
                heading(title, icon: icon)
                Spacer(minLength: 0)
                Text("\(String(value.wrappedValue))\(unit)").monospacedDigit().fontWeight(.medium).fixedSize()
                Stepper(title, value: value, in: range, step: step).labelsHidden().controlSize(.small)
            }
            Slider(value: slider, in: Double(range.lowerBound)...Double(range.upperBound)) {
                Text(title)
            }
            .labelsHidden()
            .tint(spectrum == nil ? Color.accentColor : Color.clear)
            .background {
                if let spectrum {
                    Capsule().fill(LinearGradient(colors: spectrum, startPoint: .leading, endPoint: .trailing))
                        .frame(height: 6).opacity(isEnabled && editable ? 1 : 0.4).allowsHitTesting(false)
                }
            }
            .accessibilityValue("\(String(value.wrappedValue))\(unit)")
        }
    }
}

/// Saved settings are shared across compatible lights. Names belong to the
/// individual Mac Bluetooth identifiers. Demo names and presets stay in memory.
@MainActor final class LEDLYDPresets: ObservableObject {
    private let defaults: UserDefaults?
    private let key = "LEDLYD.presets"
    private let namesKey = "LEDLYD.lightNames"
    @Published private var nicknames: [String: String] = [:]
    @Published private(set) var values: [String: LEDLYDSetting] = [:]
    @Published private(set) var namesProblem: String?
    @Published private(set) var presetsProblem: String?
    @Published var name = ""
    var title: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Recover readable presets without dropping a damaged or newer entry on the next save.
    private struct Entry: Decodable {
        let setting: LEDLYDSetting?
        init(from decoder: Decoder) throws {
            setting = try? LEDLYDSetting(from: decoder)
        }
    }

    init(defaults: UserDefaults?) {
        self.defaults = defaults
        guard let defaults else { return }
        if let raw = defaults.object(forKey: namesKey) {
            let stored = raw as? [String: Any]
            nicknames = stored?.compactMapValues { $0 as? String } ?? [:]
            if stored?.count != nicknames.count {
                namesProblem = "Some light names couldn’t be read. Renaming is disabled to protect the saved names."
            }
        }
        if defaults.object(forKey: key) != nil {
            let stored = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) }
            values = stored?.compactMapValues { entry in
                guard let setting = entry.setting, setting.valid else { return nil }
                return setting
            } ?? [:]
            if stored?.count != values.count {
                presetsProblem = "Some presets couldn’t be read. You can still use compatible presets. Editing is disabled to protect the originals."
            }
        }
    }

    func name(for device: LEDLYDDevice?) -> String {
        guard let device else { return "Connecting…" }
        let name = nicknames[device.id.uuidString]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? device.name : name
    }

    func nickname(for device: LEDLYDDevice) -> Binding<String> {
        let key = device.id.uuidString
        return Binding(get: { self.nicknames[key] ?? device.name }, set: { value in
            guard self.namesProblem == nil else { return }
            var next = self.nicknames
            if let defaults = self.defaults {
                let raw = defaults.object(forKey: self.namesKey)
                // Keep names edited elsewhere on other lights while typing.
                guard let current = raw == nil ? [:] : raw as? [String: String], current[key] == next[key] else {
                    self.namesProblem = "Saved light names changed elsewhere. Reopen the app to load the latest names."
                    return
                }
                next = current
            }
            next[key] = String(value.prefix(40))
            if let defaults = self.defaults {
                defaults.set(next, forKey: self.namesKey)
                guard defaults.object(forKey: self.namesKey) as? [String: String] == next else {
                    self.namesProblem = "Couldn’t verify the saved light name. Reopen the app to check the names."
                    return
                }
            }
            self.nicknames = next
        })
    }

    func save(_ reading: LEDLYDReport) {
        guard !title.isEmpty else { return }
        update(title, setting: reading.setting)
    }

    func remove(_ name: String) {
        update(name, setting: nil)
    }

    private func update(_ name: String, setting: LEDLYDSetting?) {
        guard presetsProblem == nil else { return }
        var next = values
        next[name] = setting
        if let defaults {
            guard let data = try? JSONEncoder().encode(next) else {
                presetsProblem = "Couldn’t save presets. The original values are unchanged."
                return
            }
            guard defaults.lightingMatches(key, expected: values, missing: [:]) else {
                presetsProblem = "Saved presets changed elsewhere. Reopen the app to load the latest presets."
                return
            }
            defaults.set(data, forKey: key)
            guard defaults.data(forKey: key) == data else {
                presetsProblem = "Couldn’t verify the saved presets. Reopen the app to check them."
                return
            }
        }
        values = next
    }
}

@MainActor private final class PresetPopover: ObservableObject {
    @Published var showingSave = false
    @Published var removing: String?
}

@MainActor private struct LEDLYDPresetRow: View {
    @ObservedObject var lamp: LEDLYDController
    @ObservedObject var presets: LEDLYDPresets
    @StateObject private var popover = PresetPopover()

    var body: some View {
        let names = presets.values.compactMap { lamp.supports($0.value) ? $0.key : nil }.sorted()
        HStack {
            Menu("Use preset") {
                ForEach(names, id: \.self) { name in
                    if let saved = presets.values[name] {
                        Button("\(name) · \(saved.label)") { lamp.adjust(saved) }
                    }
                }
                Divider()
                if presets.presetsProblem == nil {
                    Menu("Delete preset") {
                        ForEach(names, id: \.self) { name in
                            Button(name) { popover.removing = name }
                        }
                    }
                }
            }
            .disabled(names.isEmpty)
            .confirmationDialog("Delete this preset?", isPresented: Binding(
                get: { popover.removing != nil }, set: { if !$0 { popover.removing = nil } }
            ), presenting: popover.removing) { name in
                Button("Delete \(name)", role: .destructive) { presets.remove(name) }
            }
            Spacer()
            Button("Save reading…") { presets.name = ""; popover.showingSave = true }
                .disabled(lamp.phase != .ready || presets.presetsProblem != nil)
                .popover(isPresented: $popover.showingSave) {
                    if let report = lamp.reading {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Save \(report.setting.label)").font(.headline)
                            TextField("Preset name", text: $presets.name).textFieldStyle(.roundedBorder)
                            if let prior = presets.values[presets.title] {
                                Text("Replaces the saved \(prior.label) preset for all compatible lights.")
                                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                            }
                            HStack {
                                Button("Cancel") { popover.showingSave = false }
                                Spacer()
                                Button(presets.values[presets.title] == nil ? "Save" : "Replace") {
                                    presets.save(report)
                                    popover.showingSave = false
                                }
                                    .disabled(presets.title.isEmpty).buttonStyle(.borderedProminent)
                            }
                        }.padding().frame(width: 260)
                    }
                }
        }
        if names.count < presets.values.count {
            Text("Some saved presets are hidden because they don’t match this light’s current modes or limits.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
