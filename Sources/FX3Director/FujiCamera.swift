import Foundation

struct FujiReader {
    static let invalid = TetherError("The camera returned an unexpected value.")
    let data: Data
    var index = 0
    init(_ data: Data) { self.data = data }

    mutating func take<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
        let size = MemoryLayout<T>.size
        guard size <= data.count - index else { throw Self.invalid }
        defer { index += size }
        return data.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: index, as: T.self)) }
    }

    mutating func string() throws -> String {
        let n = try take(UInt8.self)
        guard n > 0 else { return "" }
        let words = try (0..<n).map { _ in try take(UInt16.self) }
        guard words.last == 0 else { throw Self.invalid }
        return String(decoding: words.dropLast(), as: UTF16.self)
    }

    mutating func array<T: FixedWidthInteger>(_ type: T.Type) throws -> [T] {
        let n = try take(UInt32.self)
        guard n <= (data.count - index) / MemoryLayout<T>.size else { throw Self.invalid }
        return try (0..<n).map { _ in try take(type) }
    }
}

private struct FujiBody {
    let operations: Set<UInt16>
    let properties: Set<UInt16>

    var hasStandbyChecks: Bool { properties.isSuperset(of: [0xD22E, 0xD284]) }
    var canPreview: Bool {
        hasStandbyChecks && operations.isSuperset(of: [0x1004, 0x1007, 0x1008, 0x1009, 0x100B, 0x1018, 0x101C])
    }
    var canWrite: Bool {
        hasStandbyChecks && operations.isSuperset(of: [0x1014, 0x1016])
    }

    init(_ data: Data) throws {
        var p = FujiReader(data)
        _ = try p.take(UInt16.self)
        _ = try p.take(UInt32.self)
        _ = try p.take(UInt16.self)
        _ = try p.string()
        _ = try p.take(UInt16.self)
        operations = Set(try p.array(UInt16.self))
        _ = try p.array(UInt16.self)
        properties = Set(try p.array(UInt16.self))
        _ = try p.array(UInt16.self)
        _ = try p.array(UInt16.self)
        _ = try p.string()
        let model = try p.string()
        let firmware = try p.string()
        // The remaining serial number is irrelevant to model verification.
        guard model == "X-S20", firmware == "3.30" else {
            throw TetherError("This connection requires a Fujifilm X-S20 with firmware 3.30.")
        }
        guard operations.contains(0x1015), FujiField.allCases.contains(where: { properties.contains($0.rawValue) }) else {
            throw TetherError("No movie settings are available. Check USB tethering mode.")
        }
    }
}

enum FujiField: UInt16, CaseIterable {
    case iso = 0xD242, aperture = 0xD240, shutter = 0xD241, whiteBalance = 0xD26C
    case kelvin = 0xD26F, compensation = 0xD243, program = 0x500E

    var title: String {
        switch self {
        case .iso: return "ISO"
        case .aperture: return "Aperture"
        case .shutter: return "Shutter"
        case .whiteBalance: return "White balance"
        case .kelvin: return "Temperature"
        case .compensation: return "Compensation"
        case .program: return "Exposure mode"
        }
    }

    func label(_ data: Data) throws -> String {
        var p = FujiReader(data)
        let text: String
        switch self {
        case .iso:
            let value = try p.take(Int32.self)
            text = value == -10 ? "Auto" : (value > 0 ? String(value) : "")
        case .aperture:
            let value = try p.take(UInt16.self)
            text = value > 0 && value < 10000 ? String(format: "f/%g",Double(value)/100) : ""
        case .shutter:
            let parts = try p.string().split(separator: ",")
            if parts.count == 2, parts[0] == "1", let n = Double(parts[1]), n.isFinite && n > 0 {
                text = String(format: "1/%g s", n)
            } else { text = "" }
        case .whiteBalance:
            let labels: [UInt16:String] = [2:"Auto", 4:"Daylight", 6:"Incandescent", 8:"Flash",
                0x8006:"Shade", 0x8007:"Kelvin", 0x8008:"Custom 1", 0x8009:"Custom 2", 0x800A:"Custom 3"]
            text = labels[try p.take(UInt16.self)] ?? ""
        case .kelvin: text = "\(try p.take(UInt16.self)) K"
        case .program:
            let value = try p.take(UInt16.self)
            text = [1: "Manual", 6: "Program", 3: "Aperture priority", 4: "Shutter priority"][value] ?? ""
        case .compensation: text = String(format: "%+.2f EV", Double(try p.take(Int16.self)) / 1000)
        }
        guard p.index == data.count else { throw FujiReader.invalid }
        return text.isEmpty ? "—" : text
    }
}

extension TetherModel {
    static let xS20 = TetherModel(name: "Fujifilm X-S20", setup:
        "Select USB Tether Shooting Auto and turn the dial to the movie icon. Connect the USB cable and leave the camera in movie standby. Requires firmware 3.30.",
        make: { FujiCamera() }, usesUSB: true)
}

@MainActor final class FujiCamera: TetherCamera {
    private let usb: any TetherConnection
    var localIdentity: String? { usb.localIdentity }
    private var body: FujiBody?
    private(set) var observation: (any CameraMovieObserver)?
    private(set) var movie: (any CameraMovie)?
    private(set) var preview: (any CameraStream)?

    convenience init() { self.init(usb: TetherUSB(vendor: 0x04CB, product: 0x02F7)) }
    init(usb: any TetherConnection) { self.usb = usb }

    func open() async throws {
        try await usb.open()
        do {
            let verified = try FujiBody(await usb.send(0x1001).data)
            body = verified
            if verified.hasStandbyChecks { observation = FujiMovie(usb: usb) }
            if verified.canWrite, verified.operations.isSuperset(of: [0x1004, 0x1007, 0x100E]),
               verified.properties.isSuperset(of: [0xD208, 0xD285]) {
                movie = FujiMovie(usb: usb)
            }
            if verified.canPreview { preview = FujiPreview(usb: usb) }
        } catch {
            try? await usb.close()
            throw error
        }
    }

    func readings() async throws -> [CameraReadout] {
        guard let body else { throw TetherError("Connect the camera first.") }
        var values = [CameraReadout]()
        for field in FujiField.allCases where body.properties.contains(field.rawValue) {
            let data = try await usb.send(0x1015, [UInt32(field.rawValue)]).data
            var row = CameraReadout(id: String(describing: field), title: field.title, value: try field.label(data))
            if field == .iso, body.canWrite {
                // A locked or unfamiliar descriptor leaves the rest of the panel usable.
                row.choices = (try? await FujiISO(usb: usb).options()) ?? []
            } else if body.canWrite, field != .kelvin || body.properties.contains(FujiField.whiteBalance.rawValue) {
                row.choices = (try? await FujiExposure(usb: usb).choices(row.id, current: row.value)) ?? []
            }
            values.append(row)
        }
        let status = FujiStatus(usb: usb, properties: body.properties, canWrite: body.canWrite)
        values += try await status.readings()
        return values
    }

    // Extra guards observed in movie standby. These values alone cannot prove
    // recording has stopped. The caller also asks the user to confirm standby.
    static func checkStandby(_ usb: any TetherTransport) async throws {
        let status = try await usb.send(0x1015, [0xD22E]).data
        let elapsed = try await usb.send(0x1015, [0xD284]).data
        var timer = FujiReader(elapsed)
        guard status == Data([1, 0]), try timer.string() == "00:00:00", timer.index == elapsed.count else {
            throw TetherError("Check that the X-S20 is in movie standby with recording stopped.")
        }
    }

    func set(_ field: CameraReadout, to requested: String) async throws -> String {
        try await set(field, to: requested, onSend: nil)
    }

    func set(_ field: CameraReadout, to requested: String, onSend: CameraWriteCheck?) async throws -> String {
        guard preview?.active != true, let body, body.canWrite, field.choices.contains(requested) else {
            throw TetherError("That setting is read-only.")
        }
        if field.id == "focus" || field.id == "filmSimulation" {
            return try await FujiStatus(usb: usb, properties: body.properties, canWrite: body.canWrite)
                .set(field, to: requested, onSend: onSend)
        }
        guard let key = FujiField.allCases.first(where: { String(describing: $0) == field.id }),
              body.properties.contains(key.rawValue),
              key != .kelvin || body.properties.contains(FujiField.whiteBalance.rawValue) else {
            throw TetherError("The camera did not advertise that property.")
        }
        if key == .iso { return try await FujiISO(usb: usb).set(requested, expecting: field.value, onSend: onSend) }
        return try await FujiExposure(usb: usb).set(field, to: requested, onSend: onSend)
    }

    func close() async throws {
        body = nil
        defer { preview = nil; movie = nil; observation = nil }
        do { try await preview?.stop() }
        catch {
            try? await usb.close()
            throw error
        }
        try await usb.close()
    }
}
