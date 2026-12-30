import Foundation

private func fujiTestString(_ value: String) -> Data {
    Data([UInt8(value.utf16.count + 1)] + (value + "\0").utf16.flatMap { [UInt8($0 & 255), UInt8($0 >> 8)] })
}

// Advertises GetDevicePropValue only. No preview, descriptor or write commands.
@MainActor private final class FujiReadLink: TetherConnection {
    var model = "X-S20", firmware = "3.30"
    var truncated = false, opened = false, unexpected = false
    var reads: [UInt32] = []
    let values: [UInt32: Data] = [
        0xD240: Data([140,0]), 0xD241: fujiTestString("1,60.0"), 0xD242: Data([246,255,255,255]),
        0xD243: Data([0,0]), 0xD26C: Data([7,128]), 0xD26F: Data([148,17]), 0x500E: Data([1,0])
    ]

    func open() async throws { opened = true }
    func close() async throws { opened = false }

    func send(_ opcode: UInt16, _ params: [UInt32], out: Data?) async throws -> TetherReply {
        if opened, out == nil, opcode == 0x1001, params.isEmpty {
            var info = Data([100,0, 14,0,0,0, 100,0, 0, 0,0, 1,0,0,0, 21,16, 0,0,0,0])
            info += Data([7,0,0,0, 64,210, 65,210, 66,210, 67,210, 108,210, 111,210, 14,80])
            info += Data([0,0,0,0, 0,0,0,0])
            info += fujiTestString("FUJIFILM") + fujiTestString(model) + fujiTestString(firmware)
            if truncated { info.removeLast() }
            return TetherReply(data: info, id: 1)
        }
        if opened, out == nil, opcode == 0x1015, params.count == 1, let value = values[params[0]] {
            reads.append(params[0])
            return TetherReply(data: value, id: UInt32(reads.count + 1))
        }
        unexpected = true
        throw TetherError("Unadvertised camera command")
    }
}

@MainActor func checkFujiCamera(_ check: (String, Bool) -> Void) async {
    var count = FujiReader(Data([255,255,255,255]))
    var text = FujiReader(Data([2,65,0]))
    var short = FujiReader(Data([1,2,3]))
    check("Fuji rejects an impossible array count", (try? count.array(UInt32.self)) == nil)
    check("Fuji rejects a truncated string", (try? text.string()) == nil)
    check("Fuji rejects a short integer", (try? short.take(Int32.self)) == nil)

    let link = FujiReadLink()
    let camera = FujiCamera(usb: link)
    do {
        try await camera.open()
        check("Read-only body hides unsupported preview", camera.preview == nil)
        let rows = try await camera.readings()
        let expected = ["iso":"Auto", "aperture":"f/1.4", "shutter":"1/60 s", "compensation":"+0.00 EV",
                        "whiteBalance":"Kelvin", "kelvin":"4500 K", "program":"Manual"]
        check("Fuji labels seven movie settings",
              Set(rows.map(\.id)) == Set(expected.keys) && rows.count == expected.count &&
              rows.allSatisfy { expected[$0.id] == $0.value })
        check("Fuji offers no edits without descriptor support", rows.allSatisfy { $0.choices.isEmpty })
        try await camera.close()
        check("Fuji reads only advertised properties and closes",
              !link.opened && !link.unexpected && Set(link.reads) == Set(link.values.keys))
    } catch {
        check("Fuji read-only session", false)
    }

    for (model, firmware, truncated) in [("X-T5", "3.30", false), ("X-S20", "3.31", false), ("X-S20", "3.30", true)] {
        let invalid = FujiReadLink()
        invalid.model = model
        invalid.firmware = firmware
        invalid.truncated = truncated
        let opened: Void? = try? await FujiCamera(usb: invalid).open()
        let name = truncated ? "truncated device info" : "\(model) firmware \(firmware)"
        check("Fuji rejects " + name, opened == nil && invalid.reads.isEmpty && !invalid.unexpected)
    }
}
