import Foundation

/// Additional movie readouts for the verified X-S20 session. Recording time
/// remaining is an estimate from the body, independent of recording status.
@MainActor struct FujiStatus {
    private enum Field: UInt16, CaseIterable {
        case battery = 0xD36B, remaining = 0xD285
        case focus = 0x500A, filmSimulation = 0xD270

        var id: String { String(describing: self) }
        var title: String {
            switch self {
            case .battery: return "Battery"
            case .remaining: return "Time remaining"
            case .focus: return "Focus mode"
            case .filmSimulation: return "Film simulation"
            }
        }

        // PTP codes are independent of display order in the camera menu.
        private static let films = [
            "PROVIA", "Velvia", "ASTIA", "PRO Neg. Hi", "PRO Neg. Std",
            "Monochrome", "Monochrome + Ye", "Monochrome + R", "Monochrome + G",
            "Sepia", "Classic Chrome", "ACROS", "ACROS + Ye", "ACROS + R", "ACROS + G",
            "ETERNA", "Classic Neg.", "ETERNA Bleach Bypass", "Nostalgic Neg.", "REALA ACE"
        ]

        func label(_ value: UInt16) -> String? {
            switch self {
            case .focus: return [1: "MF", 0x8001: "AF-S", 0x8002: "AF-C"][value]
            case .filmSimulation:
                guard value > 0, value <= Self.films.count else { return nil }
                return Self.films[Int(value) - 1]
            case .battery, .remaining: return nil
            }
        }

        func decode(_ data: Data) throws -> String {
            var reader = FujiReader(data)
            let text: String
            switch self {
            case .battery:
                // This body's PTP string reports the internal battery first.
                let parts = try reader.string().split(separator: ",", omittingEmptySubsequences: false)
                guard parts.count == 3, parts[1] == "0", parts[2] == "0",
                      (1...3).contains(parts[0].count), parts[0].utf8.allSatisfy({ (48...57).contains($0) }),
                      let charge = Int(parts[0]), charge <= 100 else { throw FujiReader.invalid }
                text = "\(charge)%"
            case .remaining:
                text = try reader.string()
                let parts = text.split(separator: ":", omittingEmptySubsequences: false)
                guard parts.count == 3, parts.allSatisfy({ part in
                    part.utf8.count == 2 && part.utf8.allSatisfy { (48...57).contains($0) }
                }), parts[1] < "60", parts[2] < "60" else { throw FujiReader.invalid }
            case .focus, .filmSimulation:
                guard let label = label(try reader.take(UInt16.self)) else { throw FujiReader.invalid }
                text = label
            }
            guard reader.index == data.count else { throw FujiReader.invalid }
            return text
        }
    }

    private let usb: any TetherTransport
    private let properties: Set<UInt16>
    private let canWrite: Bool
    private let settleDelay: Duration

    init(usb: any TetherTransport, properties: Set<UInt16>, canWrite: Bool = false,
         settleDelay: Duration = .milliseconds(160)) {
        self.usb = usb
        self.properties = properties
        self.canWrite = canWrite && properties.isSuperset(of: [0xD22E, 0xD284])
        self.settleDelay = settleDelay
    }

    private func read(_ field: Field) async throws -> String {
        let data = try await usb.send(0x1015, [UInt32(field.rawValue)]).data
        return try field.decode(data)
    }

    // Only a complete, writable UInt16 enumeration matching the current value
    // can enable controls. Unknown choices leave the setting read-only.
    private func options(_ field: Field, current: String) async throws -> [(code: UInt16, name: String)] {
        let data = try await usb.send(0x1014, [UInt32(field.rawValue)]).data
        var reader = FujiReader(data)
        let locked = TetherError("The camera changed or locked this setting. Refresh and try again.")
        guard try reader.take(UInt16.self) == field.rawValue,
              try reader.take(UInt16.self) == 4,
              try reader.take(UInt8.self) == 1 else { throw locked }
        _ = try reader.take(UInt16.self) // factory value
        guard field.label(try reader.take(UInt16.self)) == current,
              try reader.take(UInt8.self) == 2 else { throw locked }
        let count = Int(try reader.take(UInt16.self))
        guard (2...20).contains(count), data.count - reader.index == count * 2 else { throw locked }
        var result: [(code: UInt16, name: String)] = []
        for _ in 0..<count {
            let value = try reader.take(UInt16.self)
            guard let name = field.label(value), !result.contains(where: { $0.code == value }) else { throw locked }
            result.append((value, name))
        }
        guard result.contains(where: { $0.name == current }) else { throw locked }
        return result
    }

    func readings() async throws -> [CameraReadout] {
        var rows = [CameraReadout]()
        for field in Field.allCases where properties.contains(field.rawValue) {
            try Task.checkCancellation()
            // A missing card or unavailable mode need not hide the other readouts.
            let value = (try? await read(field)) ?? "—"
            var row = CameraReadout(id: field.id, title: field.title, value: value)
            if canWrite, value != "—", field == .focus || field == .filmSimulation {
                row.choices = (try? await options(field, current: value).map(\.name)) ?? []
            }
            rows.append(row)
        }
        return rows
    }

    func set(_ field: CameraReadout, to requested: String, onSend: CameraWriteCheck? = nil) async throws -> String {
        guard canWrite, let setting = Field.allCases.first(where: { $0.id == field.id }),
              setting == .focus || setting == .filmSimulation, properties.contains(setting.rawValue),
              field.choices.contains(requested) else { throw TetherError("That setting is read-only.") }
        try Task.checkCancellation()
        try await FujiCamera.checkStandby(usb)
        let choices = try await options(setting, current: field.value)
        guard choices.map(\.name) == field.choices,
              let target = choices.first(where: { $0.name == requested }),
              try await read(setting) == field.value else {
            throw TetherError("The camera settings changed. Refresh and choose again.")
        }
        if requested == field.value { return requested }
        try Task.checkCancellation()
        let data = withUnsafeBytes(of: target.code.littleEndian) { Data($0) }
        // A missing acknowledgement is ambiguous. Read back without repeating the write.
        try onSend?()
        _ = try? await usb.send(0x1016, [UInt32(setting.rawValue)], out: data)
        for _ in 0..<5 {
            try await Task.sleep(for: settleDelay)
            if (try? await read(setting)) == requested { return requested }
        }
        throw TetherError("Couldn’t verify the change. Check the camera and refresh.")
    }
}
