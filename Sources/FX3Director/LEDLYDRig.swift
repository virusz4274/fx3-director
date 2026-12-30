import Foundation
import Combine

/// Each lamp keeps the transport that discovered it. Searching again cannot
/// interrupt a connection, change a light or share another lamp's pending edits.
@MainActor final class LEDLYDRig: ObservableObject {
    @Published private(set) var lamps: [LEDLYDController] = []
    @Published private(set) var scanner: LEDLYDController
    @Published var selectedID: UUID?
    @Published var showingDiscovery = false
    @Published private(set) var storageProblem: String?
    @Published private var saved: [LEDLYDDevice] = []
    let library: LEDLYDPresets?
    private let defaults: UserDefaults?
    private var lampChanges: AnyCancellable?
    private static let devicesKey = "LEDLYD.devices.v1"
    private let makeController: @MainActor () -> LEDLYDController

    init(defaults: UserDefaults? = nil, makeController: @escaping @MainActor () -> LEDLYDController) {
        self.defaults = defaults
        library = defaults.map { LEDLYDPresets(defaults: $0) }
        self.makeController = makeController
        scanner = makeController()
        // The sidebar, search results and inspector depend on individual connections.
        lampChanges = $lamps.map { Publishers.MergeMany($0.map(\.objectWillChange)) }
            .switchToLatest().sink { [weak self] in self?.objectWillChange.send() }
        guard let defaults, defaults.object(forKey: Self.devicesKey) != nil else { return }
        guard let data = defaults.data(forKey: Self.devicesKey),
              let devices = try? JSONDecoder().decode([LEDLYDDevice].self, from: data),
              Set(devices.map(\.id)).count == devices.count else {
            storageProblem = "Couldn’t load saved lights. The list is unchanged. New lights will only stay for this session."
            return
        }
        saved = devices
        lamps = devices.map { device in
            let lamp = makeController()
            lamp.restoreDevice(device)
            checkSavedEntry(on: lamp)
            return lamp
        }
        selectedID = lamps.first?.id
    }

    var selected: LEDLYDController? { lamps.first { $0.id == selectedID } }

    func isSaved(_ lamp: LEDLYDController) -> Bool {
        saved.contains { $0.id == lamp.device?.id }
    }

    private func currentList() -> Bool {
        guard let defaults, storageProblem == nil else { return false }
        guard defaults.lightingMatches(Self.devicesKey, expected: saved, missing: []) else {
            storageProblem = "Saved lights changed elsewhere. Reopen the app to load the latest list. New connections are temporary."
            return false
        }
        return true
    }

    // Verify the list again across asynchronous Bluetooth work, including
    // automatic recovery. New, explicitly selected lamps can still be tried.
    private func checkSavedEntry(on lamp: LEDLYDController) {
        lamp.connectionAllowed = { [weak self, weak lamp] in
            guard let self, let lamp else { return false }
            return !self.isSaved(lamp) || self.currentList()
        }
    }

    /// Only the local identifier and discovery label persist. Presets and role
    /// assignments have their own lifetimes, independent of this list.
    private func store(_ devices: [LEDLYDDevice]) {
        guard let defaults, currentList(), devices != saved else { return }
        guard let data = try? JSONEncoder().encode(devices) else {
            storageProblem = "Couldn’t save the light list. The previous list is unchanged."
            return
        }
        defaults.set(data, forKey: Self.devicesKey)
        guard defaults.data(forKey: Self.devicesKey) == data else {
            storageProblem = "Couldn’t verify the saved lights. Reopen the app to check the list."
            return
        }
        saved = devices
    }

    var available: [LEDLYDDevice] {
        guard scanner.phase == .choosing else { return [] }
        // If reconnect failed, an explicit search can refresh the Bluetooth cache.
        var seen = Set(lamps.compactMap { lamp -> UUID? in
            if storageProblem == nil, lamp.phase == .idle, lamp.error != nil, isSaved(lamp) { return nil }
            return lamp.device?.id
        })
        return scanner.devices.filter { seen.insert($0.id).inserted }
    }

    func scan() async {
        // scan() creates a fresh transport, even when repeating a search.
        await scanner.scan()
    }

    func add(_ device: LEDLYDDevice) async {
        guard available.contains(device) else { return }
        showingDiscovery = false
        let lamp = scanner
        scanner = makeController()
        if let index = lamps.firstIndex(where: { $0.device?.id == device.id }) {
            lamps[index] = lamp
        } else {
            lamps.append(lamp)
        }
        selectedID = lamp.id
        checkSavedEntry(on: lamp)
        // Include a first read that succeeds during recovery after a dropped link.
        lamp.onFirstReading = { [weak self, weak lamp] device in
            guard let self, let lamp, self.lamps.contains(where: { $0 === lamp }) else { return }
            if let index = self.saved.firstIndex(where: { $0.id == device.id }) {
                var updated = self.saved
                updated[index] = device
                self.store(updated)
            } else {
                self.store(self.saved + [device])
            }
        }
        // Publish the row before waiting. A second lamp can connect in the meantime.
        await lamp.connect(device)
    }

    func reconnect(_ lamp: LEDLYDController) {
        guard lamps.contains(where: { $0 === lamp }), isSaved(lamp), currentList() else { return }
        lamp.reconnectSaved()
    }

    func disconnect(_ lamp: LEDLYDController) {
        guard isSaved(lamp) else { remove(lamp); return }
        lamp.disconnect()
    }

    func remove(_ lamp: LEDLYDController) {
        guard let index = lamps.firstIndex(where: { $0 === lamp }) else { return }
        lamp.disconnect()
        store(saved.filter { $0.id != lamp.device?.id })
        guard !isSaved(lamp) else { return }
        lamps.remove(at: index)
        if selectedID == lamp.id { selectedID = lamps.last?.id }
    }

    func cancelScan() {
        showingDiscovery = false
        scanner.disconnect()
    }

    func disconnectAll() {
        cancelScan()
        for lamp in lamps { lamp.disconnect() }
        lamps.removeAll { !isSaved($0) }
        if selected == nil { selectedID = lamps.first?.id }
    }
}
