import Foundation

/// Movie controls for a verified X-S20. Each menu entry keeps the exact PTP
/// value returned by the camera. Never construct a write from display text.
@MainActor struct FujiExposure {
    private let usb: any TetherTransport
    private let settleDelay: Duration

    init(usb: any TetherTransport, settleDelay: Duration = .milliseconds(160)) {
        self.usb = usb
        self.settleDelay = settleDelay
    }

    private struct Choice {
        let label: String
        let bytes: Data
    }

    private static let shutters = Set([
        4000,3200,2500,2000,1600,1250,1000,800,640,500,400,320,
        250,240,200,180,160,125,120,100,96,80,60
    ].map { "1,\($0).0" })

    private func property(_ id: String) throws -> FujiField {
        switch id {
        case "shutter": return .shutter
        case "aperture": return .aperture
        case "whiteBalance": return .whiteBalance
        case "kelvin": return .kelvin
        case "compensation": return .compensation
        case "program": return .program
        default: throw TetherError("That movie setting is unavailable.")
        }
    }

    private func read(_ field: FujiField) async throws -> Data {
        try await usb.send(0x1015, [UInt32(field.rawValue)]).data
    }

    private func value(_ reader: inout FujiReader, for field: FujiField) throws -> Data {
        let start = reader.index
        if field == .shutter {
            _ = try reader.string()
        } else {
            _ = try reader.take(UInt16.self)
        }
        return Data(reader.data.dropFirst(start).prefix(reader.index - start))
    }

    // Only expose values known on firmware 3.30 and listed by the current
    // mode and lens. An unfamiliar descriptor leaves that setting read-only.
    private func supported(_ bytes: Data, for field: FujiField) throws -> Bool {
        var r = FujiReader(bytes)
        switch field {
        case .shutter: return try Self.shutters.contains(r.string())
        case .aperture:
            return try [140,160,180,200,220,250,280,320,360,400,450,500,560,
                        640,710,800,900,1000,1100,1300,1400,1600].contains(r.take(UInt16.self))
        case .whiteBalance:
            return try [2,4,6,8,0x8001,0x8002,0x8003,0x8006,0x8007,0x8008,0x8009,
                        0x800A,0x8020,0x8021].contains(r.take(UInt16.self))
        case .kelvin:
            let k = try r.take(UInt16.self)
            return (2500...10000).contains(k) && k.isMultiple(of: 10)
        case .compensation:
            return try [-2000,-1667,-1333,-1000,-667,-333,0,333,667,1000,1333,1667,2000]
                .contains(r.take(Int16.self))
        case .program: return try [1,3,4,6].contains(r.take(UInt16.self))
        case .iso: return false
        }
    }

    private func descriptor(_ data: Data, for field: FujiField) throws -> (current: Data, choices: [Choice]) {
        var r = FujiReader(data)
        let type: UInt16 = field == .shutter ? 0xFFFF : (field == .compensation ? 3 : 4)
        guard try r.take(UInt16.self) == field.rawValue, try r.take(UInt16.self) == type,
              try r.take(UInt8.self) == 1 else {
            throw TetherError("This setting is unavailable or locked on the camera.")
        }
        _ = try value(&r, for: field) // factory default
        let current = try value(&r, for: field)
        guard try r.take(UInt8.self) == 2 else { throw FujiReader.invalid } // enumeration
        let count = Int(try r.take(UInt16.self))
        guard count > 0, count <= (field == .kelvin ? 751 : 128) else { throw FujiReader.invalid }
        var choices: [Choice] = []
        var labels = Set<String>()
        for _ in 0..<count {
            let bytes = try value(&r, for: field)
            guard try supported(bytes, for: field) else { throw FujiReader.invalid }
            let label = try field.label(bytes)
            // Some white balance codes have no verified label. Omit them.
            if field == .whiteBalance && label == "—" { continue }
            guard label != "—", labels.insert(label).inserted else { throw FujiReader.invalid }
            choices.append(Choice(label: label, bytes: bytes))
        }
        guard r.index == data.count, choices.contains(where: { $0.bytes == current }) else { throw FujiReader.invalid }
        return (current, choices)
    }

    private func menu(_ field: FujiField, expecting expected: String) async throws -> [Choice] {
        let data = try await usb.send(0x1014, [UInt32(field.rawValue)]).data
        let (current, choices) = try descriptor(data, for: field)
        guard try field.label(current) == expected, try await read(field) == current else {
            throw TetherError("The camera setting changed. Check the latest reading and choose again.")
        }
        // Setting a temperature never changes the white balance mode implicitly.
        if field == .kelvin, try await read(.whiteBalance) != Data([7, 128]) {
            throw TetherError("Select Kelvin white balance before adjusting temperature.")
        }
        return choices
    }

    func choices(_ id: String, current: String) async throws -> [String] {
        try await menu(property(id), expecting: current).map(\.label)
    }

    func set(_ field: CameraReadout, to requested: String, onSend: CameraWriteCheck? = nil) async throws -> String {
        try Task.checkCancellation()
        let key = try property(field.id)
        guard field.choices.contains(requested) else { throw TetherError("Choose a listed value.") }
        try await FujiCamera.checkStandby(usb)
        let fresh = try await menu(key, expecting: field.value)
        guard fresh.map(\.label) == field.choices, let target = fresh.first(where: { $0.label == requested }) else {
            throw TetherError("The camera’s choices changed. Choose again.")
        }
        if target.label == field.value { return field.value }
        try Task.checkCancellation()
        // A lost acknowledgement can still mean the change took effect. Retry reads only.
        try onSend?()
        _ = try? await usb.send(0x1016, [UInt32(key.rawValue)], out: target.bytes)
        for _ in 0..<5 {
            try await Task.sleep(for: settleDelay)
            if let data = try? await read(key), data == target.bytes {
                if key == .kelvin, try await read(.whiteBalance) != Data([7, 128]) {
                    throw TetherError("The temperature changed but Kelvin white balance is no longer active.")
                }
                return try key.label(data)
            }
        }
        throw TetherError("Couldn’t confirm the change. Check the setting on the camera.")
    }
}
