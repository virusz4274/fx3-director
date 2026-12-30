import CoreBluetooth
import Foundation

/// One selected lamp, either from an explicit search or a fresh recovery attempt.
/// All delegate calls run on the main queue, with one request outstanding at a time.
@MainActor final class LEDLYDBluetooth: NSObject, LEDLYDReconnectable {
    private enum Step { case power, scan, connect, read, writable, write }
    private var pending: (step: Step, reply: CheckedContinuation<Void, Error>)?
    private var timer: Task<Void, Never>?
    private var central: CBCentralManager?
    private var found: [UUID: (LEDLYDDevice, CBPeripheral)] = [:]
    private var lamp: CBPeripheral?
    private let serviceID = CBUUID(string: "FFF0"), writeID = CBUUID(string: "FFF3"), readID = CBUUID(string: "FFF4")
    private var tx: CBCharacteristic?, rx: CBCharacteristic?
    var onDisconnect: ((String) -> Void)?
    var onLinkLoss: ((String) -> Void)?

    nonisolated static func device(id: UUID, advertisedName: String?, name: String?) -> LEDLYDDevice? {
        let names = [advertisedName, name].compactMap { $0 }
        for family in ["LTF_MWRGB", "LYD_MWRGB", "Bough_Systems"] {
            if names.contains(where: { $0.range(of: family, options: .caseInsensitive) != nil }) {
                return LEDLYDDevice(id: id, name: "\(family) · \(id.uuidString.suffix(4))")
            }
        }
        return nil
    }

    private func startManager(timeout: Int) async throws -> CBCentralManager {
        guard central == nil else { throw LEDLYDError("Disconnect before searching again.") }
        try await wait(.power, seconds: timeout) {
            central = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        }
        guard let central, central.state == .poweredOn else { throw LEDLYDError("Turn on Bluetooth and try again.") }
        return central
    }

    func scan() async throws -> [LEDLYDDevice] {
        let central = try await startManager(timeout: 30)
        try await wait(.scan, seconds: 5) {
            // Some lamps advertise their name without listing the service.
            central.scanForPeripherals(withServices: nil)
        }
        // Disambiguate matching suffixes without showing a full Bluetooth identifier.
        let devices = found.values.map { $0.0 }.sorted { ($0.name, $0.id.uuidString) < ($1.name, $1.id.uuidString) }
        var counts: [String: Int] = [:]
        return devices.map { device in
            let n = (counts[device.name] ?? 0) + 1
            counts[device.name] = n
            return n == 1 ? device : LEDLYDDevice(id: device.id, name: "\(device.name) (\(n))")
        }
    }

    func connect(_ device: LEDLYDDevice) async throws {
        guard let central, central.state == .poweredOn, lamp == nil, let (_, candidate) = found[device.id] else {
            throw LEDLYDError("Choose a lamp from this search.")
        }
        try await open(candidate, using: central, timeout: 15)
    }

    /// Retrieve only the previously selected peripheral. Never scan, match by
    /// name, restore a setting or ask the system to reconnect automatically.
    func reconnect(_ device: LEDLYDDevice) async throws {
        let central = try await startManager(timeout: 5)
        guard let candidate = central.retrievePeripherals(withIdentifiers: [device.id])
            .first(where: { $0.identifier == device.id }) else {
            throw LEDLYDLinkLoss("The selected lamp is unavailable. Check its power and distance.")
        }
        try await open(candidate, using: central, timeout: 8)
    }

    private func open(_ candidate: CBPeripheral, using central: CBCentralManager, timeout: Int) async throws {
        guard self.central === central else { throw CancellationError() }
        if candidate.state == .disconnecting { throw LEDLYDLinkLoss("The previous connection is still closing.") }
        guard candidate.state == .disconnected,
              !central.retrieveConnectedPeripherals(withServices: [serviceID]).contains(where: { $0.identifier == candidate.identifier }) else {
            throw LEDLYDError("Another controller is using this lamp. Disconnect it first.")
        }
        try await wait(.connect, seconds: timeout) {
            found.removeAll()
            lamp = candidate
            candidate.delegate = self
            central.connect(candidate)
        }
    }

    func read() async throws -> [UInt8] {
        guard let lamp, lamp.state == .connected, let rx else { throw LEDLYDLinkLoss("The lamp disconnected.") }
        try await wait(.read) { lamp.readValue(for: rx) }
        guard let data = rx.value else { throw LEDLYDLinkLoss("The lamp returned an empty reading.") }
        return Array(data)
    }

    func waitUntilWritable() async throws {
        guard let lamp, lamp.state == .connected, let tx else { throw LEDLYDLinkLoss("The lamp disconnected.") }
        if !tx.properties.contains(.write), !lamp.canSendWriteWithoutResponse {
            try await wait(.writable) {}
        }
    }

    func write(_ bytes: [UInt8]) async throws {
        try Task.checkCancellation()
        guard let lamp, lamp.state == .connected, let tx else { throw LEDLYDLinkLoss("The lamp disconnected.") }
        if tx.properties.contains(.write) {
            try await wait(.write) { lamp.writeValue(Data(bytes), for: tx, type: .withResponse) }
        } else {
            guard pending == nil else { throw LEDLYDError("Wait for the current lamp action to finish.") }
            guard lamp === self.lamp, lamp.state == .connected, lamp.canSendWriteWithoutResponse else {
                throw LEDLYDLinkLoss("The lamp is unavailable. Check its reading.")
            }
            lamp.writeValue(Data(bytes), for: tx, type: .withoutResponse)
        }
    }

    private func wait(_ step: Step, seconds: Int = 6, begin: () -> Void) async throws {
        try Task.checkCancellation()
        guard pending == nil else { throw LEDLYDError("Wait for the current lamp action to finish.") }
        try await withCheckedThrowingContinuation { reply in
            pending = (step, reply)
            timer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                if step == .scan {
                    self.central?.stopScan()
                    self.finish(.scan)
                } else {
                    self.lost("Bluetooth timed out. Check the lamp’s power and distance.")
                }
            }
            begin()
        }
        try Task.checkCancellation()
    }

    private func finish(_ step: Step) {
        guard let request = pending, request.step == step else { return }
        timer?.cancel()
        pending = nil
        request.reply.resume()
    }

    func disconnect() { close(CancellationError()) }

    private func fail(_ message: String) {
        let idle = pending == nil
        close(LEDLYDError(message))
        if idle { onDisconnect?(message) }
    }

    private var unavailable: String? {
        switch central?.state {
        case .unauthorized: return "Allow FX3 Director in System Settings → Privacy & Security → Bluetooth."
        case .poweredOff: return "Turn on Bluetooth and search again."
        case .unsupported: return "Bluetooth Low Energy is unavailable on this Mac."
        default: return nil
        }
    }

    // A busy peripheral may temporarily run out of queue space or resources.
    // An incompatible request or a permission denial needs user intervention.
    nonisolated static func refused(_ error: Error?) -> Bool {
        guard let error = error as NSError?, error.domain == CBATTErrorDomain else { return false }
        switch CBATTError.Code(rawValue: error.code) {
        case .prepareQueueFull, .insufficientResources, .unlikelyError: return false
        default: return true
        }
    }

    /// A pending operation receives the failure directly. An idle connection
    /// uses its callback so only one recovery can be scheduled for the loss.
    private func lost(_ message: String, error: Error? = nil) {
        // Bluetooth may drop a connection before delivering the state change.
        if let unavailable { fail(unavailable); return }
        if Self.refused(error) {
            fail("The lamp refused the Bluetooth request. Check its mode and access permissions.")
            return
        }
        let idle = pending == nil
        close(LEDLYDLinkLoss(message))
        if idle { onLinkLoss?(message) }
    }

    /// Never reuse a failed connection. A late callback cannot complete a later read.
    private func close(_ error: Error) {
        timer?.cancel()
        central?.delegate = nil
        lamp?.delegate = nil
        if let central, central.state == .poweredOn {
            if central.isScanning { central.stopScan() }
            if let lamp { central.cancelPeripheralConnection(lamp) }
        }
        central = nil
        lamp = nil
        tx = nil
        rx = nil
        found.removeAll()
        pending?.reply.resume(throwing: error)
        pending = nil
    }
}

extension LEDLYDBluetooth: @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central else { return }
        switch central.state {
        case .poweredOn: finish(.power)
        case .unknown where pending?.step == .power: break
        case .resetting: lost("Bluetooth is restarting.")
        default: fail(unavailable ?? "Bluetooth is unavailable. Try again in a moment.")
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard central === self.central, pending?.step == .scan else { return }
        let local = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        if let device = Self.device(id: peripheral.identifier, advertisedName: local, name: peripheral.name) {
            found[device.id] = (device, peripheral)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central === self.central, peripheral === lamp, pending?.step == .connect else { return }
        peripheral.discoverServices([serviceID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard central === self.central, peripheral === lamp else { return }
        lost("Couldn’t connect. Close LEDLYD on the phone and try again.", error: error)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard central === self.central, peripheral === lamp else { return }
        lost("The lamp disconnected. Check its power and distance.", error: error)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === lamp, pending?.step == .connect else { return }
        if let error { lost("Couldn’t read the lamp’s services.", error: error); return }
        guard let service = peripheral.services?.first(where: { $0.uuid == serviceID }) else {
            fail("Couldn’t find the LEDLYD service on this lamp.")
            return
        }
        peripheral.discoverCharacteristics([writeID, readID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === lamp, pending?.step == .connect, service.uuid == serviceID else { return }
        if let error { lost("Couldn’t read the lamp’s Bluetooth channels.", error: error); return }
        guard let channels = service.characteristics,
              let status = channels.first(where: { $0.uuid == readID }), status.properties.contains(.read),
              let command = channels.first(where: { $0.uuid == writeID }),
              command.properties.contains(.write) || command.properties.contains(.writeWithoutResponse) else {
            fail("This lamp lacks the expected LEDLYD read and write channels.")
            return
        }
        tx = command
        rx = status
        finish(.connect)
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        if peripheral === lamp, invalidatedServices.contains(where: { $0.uuid == serviceID }) {
            lost("The lamp changed its Bluetooth services.")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === lamp, characteristic === rx, pending?.step == .read else { return }
        if let error { lost("Couldn’t read the lamp.", error: error); return }
        finish(.read)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === lamp, characteristic === tx, pending?.step == .write else { return }
        if let error { lost("The lamp didn’t acknowledge the change. Check its display.", error: error); return }
        finish(.write)
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        if peripheral === lamp { finish(.writable) }
    }
}
