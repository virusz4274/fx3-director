import Foundation

@MainActor private final class ISOTestLink: TetherTransport {
    static let auto = Data([246,255,255,255])
    static let iso400 = Data([144,1,0,0])
    var status = Data([1,0])
    var elapsed = Data([9,48,0,48,0,58,0,48,0,48,0,58,0,48,0,48,0,0,0])
    var descriptor = Data([66,210,5,0,1, 246,255,255,255, 246,255,255,255,
                           2,3,0, 160,0,0,0, 144,1,0,0, 246,255,255,255])
    var value = auto
    var readsAfterWrite: [Data?] = []
    var applyWrite = true, loseResponse = false
    var writes: [Data] = []
    var unexpected = false, verificationReads = 0
    private var verifying = false
    var iso: FujiISO { FujiISO(usb: self, settleDelay: .zero) }

    func send(_ opcode: UInt16, _ params: [UInt32], out: Data?) async throws -> TetherReply {
        func reply(_ data: Data) -> TetherReply { TetherReply(data: data, id: 1) }
        switch (opcode, params, out) {
        case (0x1015, [0xD22E], nil): return reply(status)
        case (0x1015, [0xD284], nil): return reply(elapsed)
        case (0x1014, [0xD242], nil):
            verifying = false
            return reply(descriptor)
        case (0x1015, [0xD242], nil):
            if verifying {
                verificationReads += 1
                if !readsAfterWrite.isEmpty {
                    guard let data = readsAfterWrite.removeFirst() else { throw TetherError("Read interrupted") }
                    return reply(data)
                }
            }
            return reply(value)
        case (0x1016, [0xD242], let payload?):
            verifying = true
            writes.append(payload)
            if applyWrite {
                value = payload
                descriptor.replaceSubrange(9..<13, with: payload)
            }
            if loseResponse { throw TetherError("Lost acknowledgement") }
            return reply(Data())
        default:
            unexpected = true
            throw TetherError("Unexpected command")
        }
    }
}

@MainActor func checkFujiISO(_ check: (String, Bool) -> Void) async {
    let auto = ISOTestLink.auto, fixed = ISOTestLink.iso400
    do {
        let link = ISOTestLink()
        let options = try? await link.iso.options()
        check("ISO choices come from the camera without a write",
              options == ["160", "400", "Auto"] && link.writes.isEmpty && !link.unexpected)
        let same = try? await link.iso.set("Auto", expecting: "Auto")
        check("current ISO does not need a write", same == "Auto" && link.writes.isEmpty && !link.unexpected)
        let first = try? await link.iso.set("400", expecting: "Auto")
        let second = try? await link.iso.set("Auto", expecting: "400")
        check("movie ISO 400 and Auto use signed little-endian values with readback",
              first == "400" && second == "Auto" && link.writes == [fixed,auto] &&
              link.verificationReads == 2 && !link.unexpected)
    }

    @MainActor func reject(_ name: String, _ requested: String = "400",
                           _ prepare: (ISOTestLink) -> Void = { _ in }) async {
        let link = ISOTestLink()
        _ = try? await link.iso.options()
        prepare(link)
        let result = try? await link.iso.set(requested, expecting: "Auto")
        check("ISO blocks " + name, result == nil && link.writes.isEmpty && !link.unexpected)
    }
    await reject("a changed status") { $0.status = Data([2,0]) }
    await reject("a running timer") { $0.elapsed[15] = 49 }
    await reject("extra timer bytes") { $0.elapsed.append(0) }
    await reject("a stale displayed value") {
        $0.value = fixed
        $0.descriptor.replaceSubrange(9..<13, with: fixed)
    }
    await reject("a descriptor and reading that disagree") { $0.value = fixed }
    await reject("an extra value byte") { $0.value.append(0) }
    await reject("an unlisted step", "800")
    await reject("an alternative spelling", "0400")
    await reject("an encoded Auto value", "-10")
    await reject("a different property") { $0.descriptor[0] = 65 }
    await reject("unsigned ISO") { $0.descriptor[2] = 6 }
    await reject("a newly locked setting") { $0.descriptor[4] = 0 }
    await reject("a range instead of a list") { $0.descriptor[13] = 1 }
    await reject("an excessive count") { $0.descriptor[15] = 255 }
    await reject("a truncated descriptor") { $0.descriptor.removeLast() }
    await reject("trailing descriptor data") { $0.descriptor.append(0) }
    await reject("a duplicate option") { $0.descriptor.replaceSubrange(16..<20, with: fixed) }
    await reject("an unsupported step", "401") { $0.descriptor[20] = 145 }
    await reject("a missing current value") { $0.descriptor.replaceSubrange(24..<28, with: [200,0,0,0]) }

    do {
        let link = ISOTestLink()
        link.loseResponse = true
        link.readsAfterWrite = [nil, auto, fixed]
        let confirmed = try? await link.iso.set("400", expecting: "Auto")
        check("a lost reply allows delayed ISO confirmation without a second write",
              confirmed == "400" && link.writes == [fixed] && link.verificationReads == 3 && !link.unexpected)
    }
    for uncertain in [false, true] {
        let link = ISOTestLink()
        link.applyWrite = false
        link.loseResponse = uncertain
        let result = try? await link.iso.set("400", expecting: "Auto")
        check("unconfirmed ISO fails after bounded reads, lost reply \(uncertain)",
              result == nil && link.writes == [fixed] && link.verificationReads == 5 && !link.unexpected)
    }
}
