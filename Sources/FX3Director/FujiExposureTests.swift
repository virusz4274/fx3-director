import Foundation

private func exposureText(_ text: String) -> Data {
    Data([UInt8(text.utf16.count + 1)] + (text + "\0").utf16.flatMap { [UInt8($0 & 255), UInt8($0 >> 8)] })
}

@MainActor private final class ExposureWire: TetherTransport {
    let property: UInt32
    var status = Data([1,0])
    var elapsed = exposureText("00:00:00")
    var mode = Data([7,128])
    var descriptor: Data
    var value: Data
    var answered: [Data?] = []
    var writes: [Data] = []
    var refuse = false, loseReply = false, unexpected = false
    var subject: FujiExposure { FujiExposure(usb: self, settleDelay: .zero) }

    init(_ code: UInt16, type: UInt16 = 4, values: [Data]) {
        property = UInt32(code)
        value = values[0]
        let count = values.count
        descriptor = Data([UInt8(code & 255),UInt8(code >> 8),UInt8(type & 255),UInt8(type >> 8),1])
        descriptor += type == 0xFFFF ? exposureText("") : value
        descriptor += value + Data([2,UInt8(count & 255),UInt8(count >> 8)])
        for item in values { descriptor += item }
    }

    func send(_ opcode: UInt16, _ params: [UInt32], out: Data?) async throws -> TetherReply {
        func reply(_ data: Data) -> TetherReply { TetherReply(data: data, id: 1) }
        switch (opcode, params, out) {
        case (0x1015, [0xD22E], nil): return reply(status)
        case (0x1015, [0xD284], nil): return reply(elapsed)
        case (0x1015, [0xD26C], nil) where property == 0xD26F: return reply(mode)
        case (0x1014, [property], nil): return reply(descriptor)
        case (0x1015, [property], nil):
            if !writes.isEmpty, !answered.isEmpty {
                guard let data = answered.removeFirst() else { throw TetherError("Simulated read error") }
                return reply(data)
            }
            return reply(value)
        case (0x1016, [property], let bytes?):
            writes.append(bytes)
            if !refuse { value = bytes }
            if loseReply { throw TetherError("Simulated lost reply") }
            return reply(Data())
        default:
            unexpected = true
            throw TetherError("Unexpected camera request")
        }
    }
}

@MainActor func checkFujiExposure(_ check: (String, Bool) -> Void) async {
    let wide = Data([140,0]), next = Data([160,0]), kelvin = Data([7,128]), auto = Data([2,0])
    let slow = exposureText("1,60.0"), fast = exposureText("1,80.0")
    let cold = Data([148,17]), warm = Data([158,17]) // 4500 and 4510 K
    let cases: [(String, UInt16, UInt16, Data, Data, String, String)] = [
        ("aperture", 0xD240, 4, wide, next, "f/1.4", "f/1.6"),
        ("shutter", 0xD241, 0xFFFF, slow, fast, "1/60 s", "1/80 s"),
        ("whiteBalance", 0xD26C, 4, kelvin, auto, "Kelvin", "Auto"),
        ("kelvin", 0xD26F, 4, cold, warm, "4500 K", "4510 K"),
        ("compensation", 0xD243, 3, Data([0,0]), Data([179,254]), "+0.00 EV", "-0.33 EV"),
        ("program", 0x500E, 4, Data([1,0]), Data([3,0]), "Manual", "Aperture priority")
    ]
    for (id, code, type, before, after, original, target) in cases {
        let wire = ExposureWire(code, type: type, values: [before, after])
        let options = try? await wire.subject.choices(id, current: original)
        check("Fuji \(id) lists current choices without writes", options == [original,target] && wire.writes.isEmpty)
        let row = CameraReadout(id: id, title: id, value: original, choices: options ?? [])
        let same = try? await wire.subject.set(row, to: original)
        check("Fuji \(id) skips a redundant change", same == original && wire.writes.isEmpty)
        wire.loseReply = true
        wire.answered = [nil, before, after]
        let changed = try? await wire.subject.set(row, to: target)
        check("Fuji \(id) sends only the listed bytes and verifies a lost reply",
              changed == target && wire.writes == [after] && wire.answered.isEmpty && !wire.unexpected)
    }

    let lens = CameraReadout(id: "aperture", title: "Aperture", value: "f/1.4", choices: ["f/1.4","f/1.6"])
    @MainActor func reject(_ name: String, _ prepare: (ExposureWire) -> Void) async {
        let wire = ExposureWire(0xD240, values: [wide, next])
        prepare(wire)
        let observed = try? await wire.subject.set(lens, to: "f/1.6")
        check("Fuji blocks " + name, observed == nil && wire.writes.isEmpty && !wire.unexpected)
    }
    await reject("a status change") { $0.status = Data([2,0]) }
    await reject("a running timer") { $0.elapsed = exposureText("00:00:01") }
    await reject("a locked lens") { $0.descriptor[4] = 0 }
    await reject("another property") { $0.descriptor[0] = 66 }
    await reject("the wrong data type") { $0.descriptor[2] = 3 }
    await reject("a malformed count") { $0.descriptor[11] = 255 }
    await reject("a truncated descriptor") { $0.descriptor.removeLast() }
    await reject("extra descriptor bytes") { $0.descriptor.append(0) }
    await reject("a duplicate option") { $0.descriptor[14] = 140 }
    await reject("a missing step") { $0.descriptor[14] = 180 }
    await reject("a stale display") { $0.value = next; $0.descriptor[7] = 160 }
    await reject("a conflicting readback") { $0.value = next }
    let failed = ExposureWire(0xD240, values: [wide, next])
    failed.refuse = true
    let confirmed = try? await failed.subject.set(lens, to: "f/1.6")
    check("Fuji ignores a success reply without matching readback", confirmed == nil && failed.writes == [next])

    let speeds = ExposureWire(0xD241, type: 0xFFFF, values: [slow, exposureText("1,80e0")])
    let invalid = try? await speeds.subject.choices("shutter", current: "1/60 s")
    check("Fuji rejects a nonstandard shutter string", invalid == nil && speeds.writes.isEmpty)
    let temperatures = stride(from: 2500, through: 10000, by: 10).map { Data([UInt8($0 & 255), UInt8($0 >> 8)]) }
    let wb = ExposureWire(0xD26F, values: temperatures)
    let choices = try? await wb.subject.choices("kelvin", current: "2500 K")
    check("Fuji handles all 751 temperature choices", choices?.count == 751 && choices?.last == "10000 K")
    wb.mode = auto
    let row = CameraReadout(id: "kelvin", title: "Temperature", value: "2500 K", choices: choices ?? [])
    let result = try? await wb.subject.set(row, to: "4500 K")
    check("Fuji leaves white balance unchanged if Kelvin mode is no longer active",
          result == nil && wb.writes.isEmpty && !wb.unexpected)
}
