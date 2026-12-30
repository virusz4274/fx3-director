import Foundation
import Combine
import StudioCore

struct LEDLYDDevice: Identifiable, Equatable, Codable {
    let id: UUID
    let name: String
}

@MainActor protocol LEDLYDTransport: AnyObject {
    var onDisconnect: ((String) -> Void)? { get set }
    func scan() async throws -> [LEDLYDDevice]
    func connect(_ device: LEDLYDDevice) async throws
    func read() async throws -> [UInt8]
    /// Wait for transport capacity here. A write may wait for acknowledgement only after sending.
    func waitUntilWritable() async throws
    func write(_ bytes: [UInt8]) async throws
    func disconnect()
}

extension LEDLYDTransport {
    func waitUntilWritable() async throws {}
}

@MainActor protocol LEDLYDReconnectable: LEDLYDTransport {
    var onLinkLoss: ((String) -> Void)? { get set }
    func reconnect(_ device: LEDLYDDevice) async throws
}

/// Only transient transport failures qualify for automatic recovery.
struct LEDLYDLinkLoss: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct LEDLYDError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Only the active mode's fields belong in a preset. Existing white presets
/// decode without hue or saturation.
struct LEDLYDSetting: Codable, Equatable {
    static let whiteTemperatures = 2500...9900
    var brightness: Int
    var kelvin: Int?
    var hue: Int?
    var saturation: Int?
    var isHSI: Bool { hue != nil && saturation != nil }

    var valid: Bool {
        guard (1...100).contains(brightness) else { return false }
        if let kelvin {
            return hue == nil && saturation == nil && Self.whiteTemperatures.contains(kelvin) && kelvin % 100 == 0
        }
        guard let hue, let saturation else { return false }
        return (0...360).contains(hue) && (0...100).contains(saturation)
    }

    var label: String {
        if let kelvin { return "\(brightness)% · \(kelvin) K" }
        if let hue, let saturation { return "\(brightness)% · \(hue)° · \(saturation)% sat" }
        return "Unknown"
    }
}

/// Connected LEDLYD lamps report the active mode, not a capability mask.
/// Preserve the inactive mode's bytes and effect parameters verbatim.
struct LEDLYDReport: Equatable {
    private let bytes: [UInt8]
    var brightness: Int { Int(bytes[2]) }
    var kelvin: Int { Int(bytes[3]) * 100 }
    var setting: LEDLYDSetting {
        if bytes[0] == 2 {
            return LEDLYDSetting(brightness: brightness, hue: Int(bytes[4]) | (Int(bytes[5]) << 8),
                                 saturation: Int(bytes[6]))
        }
        return LEDLYDSetting(brightness: brightness, kelvin: kelvin)
    }

    init(_ bytes: [UInt8]) throws {
        self.bytes = bytes
        guard bytes.count == 10, bytes[0] == 1 || bytes[0] == 2, setting.valid else {
            throw LEDLYDError("Unexpected lamp reading. Select white (CCT) or colour (HSI) on the lamp and reconnect.")
        }
    }

    func command(for target: LEDLYDSetting) throws -> [UInt8] {
        guard target.valid, target != setting else {
            throw LEDLYDError("Choose a different valid light setting.")
        }
        var command = bytes
        command[2] = UInt8(target.brightness)
        if let kelvin = target.kelvin {
            command[0] = 1
            command[3] = UInt8(kelvin / 100)
        } else if let hue = target.hue, let saturation = target.saturation {
            command[0] = 2
            command[4] = UInt8(truncatingIfNeeded: hue)
            command[5] = UInt8(hue >> 8)
            command[6] = UInt8(saturation)
        }
        return command
    }

    func matchesExceptTemperature(_ command: [UInt8]) -> Bool {
        bytes.prefix(3) == command.prefix(3) && bytes.dropFirst(4) == command.dropFirst(4)
    }
}

@MainActor final class LEDLYDController: ObservableObject, Identifiable {
    let id = UUID()
    private(set) var generation = UInt64.random(in: 1...UInt64.max)
    /// Supplied by integrated studio sessions. Standalone lamps stay independent.
    var isLocked: @MainActor () -> Bool = { false }
    var connectionAllowed: @MainActor () -> Bool = { true }
    var sceneAllowed: (@MainActor () -> Bool)?
    var onFirstReading: ((LEDLYDDevice) -> Void)?
    enum Phase { case idle, scanning, choosing, connecting, ready, refreshing, updating, reconnecting }
    @Published private(set) var phase = Phase.idle
    @Published private(set) var devices: [LEDLYDDevice] = []
    @Published private(set) var device: LEDLYDDevice?
    @Published private(set) var reading: LEDLYDReport?
    @Published private(set) var error: String?
    @Published private(set) var canReconnect = false
    @Published private(set) var usingLampReading = false
    @Published private(set) var target = LEDLYDSetting(brightness: 1, kelvin: 2500)
    @Published private(set) var kelvinRange = LEDLYDSetting.whiteTemperatures
    /// An automatic clamp may temporarily be higher than the user's saved limit.
    private var chosenMinimum: Int?
    @Published private(set) var minimumProblem: String?
    var minimumIsSaved: Bool { defaults != nil && minimumProblem == nil && chosenMinimum == kelvinRange.lowerBound }
    private var lowestReading: Int?
    private var lastColour: LEDLYDSetting?
    private var lastKelvin: Int?
    var supportsColour: Bool { lastColour != nil }
    var supportsWhite: Bool { lastKelvin != nil }

    func supports(_ setting: LEDLYDSetting) -> Bool {
        guard setting.valid else { return false }
        if let kelvin = setting.kelvin { return supportsWhite && kelvinRange.contains(kelvin) }
        return supportsColour
    }

    func selectColour(_ colour: Bool) {
        guard colour != target.isHSI else { return }
        if colour, var saved = lastColour {
            saved.brightness = target.brightness
            adjust(saved)
        } else if !colour, let lastKelvin {
            // The inactive white field in an HSI report can predate the slider minimum.
            adjust(.init(brightness: target.brightness, kelvin: max(lastKelvin, kelvinRange.lowerBound)))
        }
    }

    private let makeTransport: @MainActor () -> LEDLYDTransport
    private let settleDelay: TimeInterval
    private let retryDelays: [TimeInterval]
    private let reconnectDelays: [TimeInterval]
    private let defaults: UserDefaults?
    private var transport: LEDLYDTransport?
    private var updates: Task<Void, Never>?
    private var recovery: Task<Void, Never>?

    init(makeTransport: @escaping @MainActor () -> LEDLYDTransport,
         settleDelay: TimeInterval = 0.25, retryDelays: [TimeInterval] = [0.55, 0.9, 1.0, 1.5, 2.0],
         reconnectDelays: [TimeInterval] = [0.8, 2, 4],
         defaults: UserDefaults? = nil) {
        self.makeTransport = makeTransport
        self.settleDelay = settleDelay
        self.retryDelays = retryDelays
        self.reconnectDelays = reconnectDelays
        self.defaults = defaults
    }

    // A working minimum belongs to this peripheral, never to its advertised family.
    private var minimumKey: String? { device.map { "LEDLYD.minimumKelvin.\($0.id.uuidString)" } }
    private static let lowStops = [2600, 2700]

    private func storeMinimum(_ next: Int?) -> Bool {
        guard let defaults, let minimumKey else { return true }
        guard minimumProblem == nil else { return false }
        func matches(_ expected: Int?) -> Bool {
            guard let raw = defaults.object(forKey: minimumKey) else { return expected == nil }
            guard let stored = raw as? Int else { return false }
            return stored == expected
        }
        guard matches(chosenMinimum) else {
            minimumProblem = "The saved minimum changed elsewhere. Reconnect this light to load it."
            return false
        }
        if let next { defaults.set(next, forKey: minimumKey) }
        else if chosenMinimum != nil { defaults.removeObject(forKey: minimumKey) }
        else { return true }
        guard matches(next) else {
            minimumProblem = "Couldn’t verify the saved minimum. Reconnect this light to check its limit."
            return false
        }
        return true
    }

    func resetTemperatureRange() {
        // A lower reading always reopens the slider, even if another copy
        // has since saved a different limit that we must leave untouched.
        _ = storeMinimum(nil)
        chosenMinimum = nil
        kelvinRange = LEDLYDSetting.whiteTemperatures
    }

    var suggestedMinimum: Int? {
        guard let value = reading?.setting.kelvin, Self.lowStops.contains(value),
              value == lowestReading, value >= kelvinRange.lowerBound, value != chosenMinimum else { return nil }
        return value
    }

    func useReportedMinimum() {
        guard phase == .ready, let minimum = suggestedMinimum, storeMinimum(minimum) else { return }
        chosenMinimum = minimum
        kelvinRange = minimum...LEDLYDSetting.whiteTemperatures.upperBound
    }

    private func closeLink() {
        let old = transport
        transport = nil
        old?.onDisconnect = nil
        (old as? LEDLYDReconnectable)?.onLinkLoss = nil
        old?.disconnect()
    }

    func disconnect() {
        generation &+= 1
        sceneAllowed = nil
        recovery?.cancel()
        recovery = nil
        updates?.cancel()
        updates = nil
        closeLink()
        devices = []
        // Keep the device label on a failed row but forget its capabilities.
        lastColour = nil
        lastKelvin = nil
        lowestReading = nil
        chosenMinimum = nil
        minimumProblem = nil
        kelvinRange = LEDLYDSetting.whiteTemperatures
        reading = nil
        canReconnect = false
        usingLampReading = false
        error = nil
        phase = .idle
    }

    // A cancelled search or an old connection must never update a later session.
    private func fail(_ link: LEDLYDTransport, _ message: String) {
        guard link === transport else { return }
        disconnect()
        error = message
    }

    private func watch(_ link: LEDLYDTransport) {
        link.onDisconnect = { [weak self, weak link] message in
            if let link { self?.fail(link, message) }
        }
        (link as? LEDLYDReconnectable)?.onLinkLoss = { [weak self, weak link] message in
            if let link { self?.handle(link, LEDLYDLinkLoss(message)) }
        }
    }

    private func handle(_ link: LEDLYDTransport, _ failure: Error) {
        guard link === transport else { return }
        guard failure is LEDLYDLinkLoss, link is LEDLYDReconnectable, let device else {
            fail(link, failure.localizedDescription)
            return
        }
        startRecovery(device)
    }

    func retryConnection() {
        guard phase == .idle, canReconnect, let device else { return }
        startRecovery(device)
    }

    /// Restoring a row must not open Bluetooth or provide a stale reading to scenes.
    func restoreDevice(_ saved: LEDLYDDevice) {
        guard phase == .idle, device == nil else { return }
        device = saved
    }

    func reconnectSaved() {
        guard phase == .idle, let device, !isLocked() else { return }
        startRecovery(device, manual: true)
    }

    /// A group reconnect waits for this lamp's first reading or failure before opening the next link.
    func waitForReconnect() async { await recovery?.value }

    /// Never repeat a write after losing its acknowledgement. A replacement
    /// connection must supply a fresh report before accepting a new edit.
    private func startRecovery(_ device: LEDLYDDevice, manual: Bool = false) {
        disconnect()
        phase = .reconnecting
        recovery = Task { await self.reconnect(device, delays: manual ? [0] : reconnectDelays) }
    }

    private func reconnect(_ device: LEDLYDDevice, delays: [TimeInterval]) async {
        defer { if !Task.isCancelled { recovery = nil } }
        for delay in delays {
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled else { return }
            guard connectionAllowed() else { disconnect(); return }
            guard let link = makeTransport() as? LEDLYDReconnectable else { break }
            transport = link
            // A drop between connection and the first read belongs to this
            // attempt. It must not start another retry loop.
            var interruption: Error?
            link.onLinkLoss = { interruption = LEDLYDLinkLoss($0) }
            link.onDisconnect = { interruption = LEDLYDError($0) }
            do {
                try await link.reconnect(device)
                guard link === transport, !Task.isCancelled else { return }
                if let interruption { throw interruption }
                let report = try LEDLYDReport(await link.read())
                guard link === transport, !Task.isCancelled else { return }
                if let interruption { throw interruption }
                guard connectionAllowed() else { disconnect(); return }
                restoreMinimum()
                watch(link)
                show(report, fromLamp: true)
                return
            } catch {
                guard link === transport, !Task.isCancelled else { return }
                let failure = interruption ?? error
                guard failure is LEDLYDLinkLoss else {
                    fail(link, failure.localizedDescription)
                    return
                }
                closeLink()
            }
        }
        guard !Task.isCancelled else { return }
        phase = .idle
        canReconnect = true
        error = "Light unavailable. Check its power and Bluetooth range."
    }

    func scan() async {
        guard phase == .idle || phase == .choosing else { return }
        disconnect()
        device = nil
        let link = makeTransport()
        transport = link
        watch(link)
        phase = .scanning
        do {
            let found = try await link.scan()
            guard link === transport else { return }
            guard !found.isEmpty else {
                throw LEDLYDError("No LEDLYD lamps found. Check the power and disconnect any other controller, then try again.")
            }
            devices = found
            phase = .choosing
        } catch { fail(link, error.localizedDescription) }
    }

    private func restoreMinimum() {
        guard let minimumKey, let raw = defaults?.object(forKey: minimumKey) else { return }
        guard let minimum = raw as? Int, Self.lowStops.contains(minimum) else {
            minimumProblem = "Couldn’t read this light’s saved minimum. The stored value is unchanged."
            return
        }
        chosenMinimum = minimum
        kelvinRange = minimum...LEDLYDSetting.whiteTemperatures.upperBound
    }

    func connect(_ device: LEDLYDDevice) async {
        guard phase == .choosing, devices.contains(device), let link = transport else { return }
        self.device = device
        guard connectionAllowed() else { disconnect(); return }
        restoreMinimum()
        phase = .connecting
        do {
            try await link.connect(device)
            guard link === transport else { return }
            try await readCurrent(link)
        } catch { handle(link, error) }
    }

    func refresh() async {
        guard phase == .ready, let link = transport else { return }
        phase = .refreshing
        do { try await readCurrent(link) }
        catch { handle(link, error) }
    }

    private func readCurrent(_ link: LEDLYDTransport) async throws {
        let report = try LEDLYDReport(await link.read())
        guard link === transport else { return }
        if reading == nil && !connectionAllowed() { disconnect(); return }
        show(report)
    }

    private func show(_ report: LEDLYDReport, fromLamp: Bool = false) {
        remember(report)
        target = report.setting
        usingLampReading = fromLamp
        error = nil
        phase = .ready
        if let device, let onFirstReading {
            self.onFirstReading = nil
            onFirstReading(device)
        }
    }

    private func remember(_ report: LEDLYDReport) {
        // Even white-only lamps can advertise an RGB name and unused hue bytes.
        // Require a live HSI report in this connection before allowing colour.
        if report.setting.isHSI { lastColour = report.setting }
        if let kelvin = report.setting.kelvin {
            lowestReading = min(lowestReading ?? kelvin, kelvin)
            if kelvin < kelvinRange.lowerBound {
                if let chosenMinimum, kelvin >= chosenMinimum {
                    kelvinRange = chosenMinimum...LEDLYDSetting.whiteTemperatures.upperBound
                } else {
                    resetTemperatureRange()
                }
            }
        }
        if LEDLYDSetting.whiteTemperatures.contains(report.kelvin) { lastKelvin = report.kelvin }
        reading = report
    }

    /// Only explicit control edits start a writer. Reads and reconnects never echo a setting.
    @discardableResult
    func adjust(_ setting: LEDLYDSetting, fromScene: Bool = false) -> Task<Void, Never>? {
        guard phase == .ready || phase == .updating, let link = transport, reading != nil,
              (sceneAllowed != nil) == fromScene,
              !isLocked(), sceneAllowed?() != false, supports(setting), setting != target,
              (try? lightCapabilities.validate(setting.patch)) != nil else { return nil }
        target = setting
        usingLampReading = false
        if let updates { return updates }
        phase = .updating
        let worker = Task { await self.sendLatest(on: link) }
        updates = worker
        return worker
    }

    /// Keep one transaction in flight. New slider events replace the target even
    /// while a prior write awaits confirmation. Never replay intermediate positions.
    private func sendLatest(on link: LEDLYDTransport) async {
        guard link === transport else { return }
        defer {
            if link === transport {
                updates = nil
                if phase == .updating { phase = .ready }
            }
        }
        do {
            try Task.checkCancellation()
            while let baseline = reading, target != baseline.setting {
                // A queued write may outlive a permission, a take lock or the lamp reading.
                // Do all preflight checks after the transport is ready to send.
                try await link.waitUntilWritable()
                guard link === transport else { return }
                try Task.checkCancellation()
                var current = try LEDLYDReport(await link.read())
                guard link === transport else { return }
                if current != baseline {
                    // A late status packet can briefly show the previous setting.
                    // Never overwrite a persistent change from another control.
                    try await Task.sleep(for: .seconds(settleDelay))
                    try Task.checkCancellation()
                    current = try LEDLYDReport(await link.read())
                    guard link === transport else { return }
                }
                guard current == baseline else {
                    show(current, fromLamp: true)
                    return
                }
                let requested = target
                guard !isLocked(), sceneAllowed?() != false else {
                    show(current, fromLamp: true)
                    return
                }
                guard supports(requested), requested != current.setting else { return }
                try Task.checkCancellation()
                let command = try current.command(for: requested)
                try await link.write(command)
                guard link === transport else { return }
                let (report, stable) = try await readBack(requested, on: link)
                guard link === transport else { return }
                guard report.setting == requested else {
                    // Rebase on the lamp, dropping stale edits. A slow reply alone
                    // must never create a persistent limit in the user's preferences.
                    show(report, fromLamp: true)
                    if stable, let before = current.setting.kelvin, let wanted = requested.kelvin,
                       let actual = suggestedMinimum, wanted < actual, actual < before,
                       report.matchesExceptTemperature(command) {
                        kelvinRange = actual...LEDLYDSetting.whiteTemperatures.upperBound
                    }
                    return
                }
                remember(report)
            }
        } catch { handle(link, error) }
    }

    /// Even a fast Bluetooth acknowledgement can precede the physical change.
    /// Waiting before the first read also spaces out writes, including across gestures.
    private func readBack(_ requested: LEDLYDSetting, on link: LEDLYDTransport) async throws -> (LEDLYDReport, stable: Bool) {
        func read(after delay: TimeInterval) async throws -> LEDLYDReport {
            try await Task.sleep(for: .seconds(delay))
            try Task.checkCancellation()
            return try LEDLYDReport(await link.read())
        }
        // Include time spent waiting for Bluetooth in the retry budget.
        let deadline = ContinuousClock.now + .seconds(7)
        var report = try await read(after: settleDelay)
        var previous: LEDLYDReport?
        for delay in retryDelays {
            if report.setting == requested || ContinuousClock.now + .seconds(delay) > deadline { break }
            previous = report
            report = try await read(after: delay)
        }
        return (report, previous == report)
    }
}
