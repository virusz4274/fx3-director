import Foundation

private func statusText(_ string: String) -> Data {
    let words = (string + "\0").utf16
    return Data([UInt8(words.count)] + words.flatMap { [UInt8($0 & 255), UInt8($0 >> 8)] })
}

@MainActor private final class StatusTestLink: TetherTransport {
    var values: [UInt16: Data] = [
        0xD22E: Data([1, 0]), 0xD284: statusText("00:00:00"),
        0xD36B: statusText("82,0,0"), 0xD285: statusText("05:06:50"),
        0x500A: Data([2, 128]), 0xD270: Data([1, 0])
    ]
    var descriptors: [UInt16: Data] = [
        0x500A: Data([10,80,4,0,1, 1,128, 2,128, 2,3,0, 1,0,1,128,2,128]),
        0xD270: Data([112,210,4,0,1, 1,0, 1,0, 2,20,0] + (1...20).flatMap { [UInt8($0), 0] })
    ]
    var writes = [(UInt16, Data)]()
    var requests = [UInt16]()
    var loseReply = false, apply = true, unexpected = false
    var verificationReads = 0
    var status: FujiStatus {
        FujiStatus(usb: self, properties: Set(values.keys), canWrite: true, settleDelay: .zero)
    }

    func send(_ opcode: UInt16, _ params: [UInt32], out: Data?) async throws -> TetherReply {
        guard params.count == 1, let key = UInt16(exactly: params[0]) else {
            unexpected = true
            throw FujiReader.invalid
        }
        requests.append(key)
        if opcode == 0x1015, out == nil, let data = values[key] {
            if writes.last?.0 == key { verificationReads += 1 }
            return TetherReply(data: data, id: 1)
        }
        if opcode == 0x1014, out == nil, let data = descriptors[key] {
            return TetherReply(data: data, id: 1)
        }
        if opcode == 0x1016, descriptors[key] != nil, let out {
            writes.append((key, out))
            if apply { values[key] = out }
            if loseReply { throw TetherError("Missing response") }
            return TetherReply(data: Data(), id: 1)
        }
        unexpected = true
        throw FujiReader.invalid
    }
}

@MainActor func checkFujiStatus(_ check: (String, Bool) -> Void) async {
    let link = StatusTestLink()
    guard let rows = try? await link.status.readings(),
          let focus = rows.first(where: { $0.id == "focus" }),
          let film = rows.first(where: { $0.id == "filmSimulation" }) else {
        check("Fuji status fields", false)
        return
    }
    check("Fuji battery and remaining time use the camera’s read-only strings",
          rows.count == 4 && rows[0].id == "battery" && rows[0].value == "82%" &&
          rows[1].id == "remaining" && rows[1].value == "05:06:50" &&
          rows.prefix(2).allSatisfy { $0.choices.isEmpty } && link.writes.isEmpty && !link.unexpected)
    check("Fuji focus modes and simulation menu follow the camera's enumeration",
          focus.value == "AF-C" && focus.choices == ["MF", "AF-S", "AF-C"] &&
          film.value == "PROVIA" && film.choices.count == 20 &&
          film.choices.suffix(2) == ["Nostalgic Neg.", "REALA ACE"] && film.choices[10] == "Classic Chrome")

    let readOnly = StatusTestLink()
    let limited = FujiStatus(usb: readOnly, properties: [0x500A, 0xD285], canWrite: true)
    let limitedRows = try? await limited.readings()
    check("Fuji only reads advertised properties and needs both standby checks for edits",
          readOnly.requests == [0xD285, 0x500A] && limitedRows?.allSatisfy { $0.choices.isEmpty } == true)
    let locked = FujiStatus(usb: readOnly, properties: Set(readOnly.values.keys))
    let blocked = try? await locked.set(focus, to: "MF")
    check("Fuji requires advertised write support", blocked == nil && readOnly.writes.isEmpty)

    for (code, text) in [(0xD36B, "101,0,0"), (0xD36B, "-1,0,0"), (0xD36B, "82,0"),
                         (0xD285, "05:60:00"), (0xD285, "00:01:60"), (0xD285, "AA:01:02")] {
        let invalid = StatusTestLink()
        invalid.values[UInt16(code)] = statusText(text)
        let values = try? await invalid.status.readings()
        check("Fuji rejects malformed status \(text)", values?.filter { $0.value == "—" }.count == 1 &&
              invalid.writes.isEmpty && !invalid.unexpected)
    }

    @MainActor func reject(_ test: String, field: CameraReadout = focus, target: String = "MF",
                           prepare: (StatusTestLink) -> Void = { _ in }) async {
        let stub = StatusTestLink()
        prepare(stub)
        let result = try? await stub.status.set(field, to: target)
        check("Fuji blocks " + test, result == nil && stub.writes.isEmpty && !stub.unexpected)
    }
    await reject("read-only status edits", field: CameraReadout(id: "battery", title: "", value: "", choices: ["MF"]))
    await reject("a change outside standby") { $0.values[0xD22E] = Data([2, 0]) }
    await reject("a running movie timer") { $0.values[0xD284] = statusText("00:00:04") }
    await reject("focus that has changed since refresh") { $0.values[0x500A] = Data([1, 0]) }
    await reject("a different descriptor") { $0.descriptors[0x500A]?[0] = 1 }
    await reject("signed focus values") { $0.descriptors[0x500A]?[2] = 3 }
    await reject("a locked lens") { $0.descriptors[0x500A]?[4] = 0 }
    await reject("a different descriptor value") { $0.descriptors[0x500A]?[7] = 1 }
    await reject("duplicate focus modes") { $0.descriptors[0x500A]?[14] = 2 }
    await reject("malformed film data", field: film, target: "Velvia") { $0.descriptors[0xD270]?.removeLast() }
    await reject("an unknown film", field: film, target: "Velvia") { $0.descriptors[0xD270]?[50] = 21 }
    await reject("an unlisted film", field: film, target: "Other")

    let same = try? await link.status.set(focus, to: "AF-C")
    check("Fuji unchanged focus requires no write", same == "AF-C" && link.writes.isEmpty)
    link.loseReply = true
    let result = try? await link.status.set(focus, to: "AF-S")
    let simulation = try? await link.status.set(film, to: "Classic Chrome")
    check("Fuji verifies two-byte focus and movie film writes after lost replies",
          result == "AF-S" && simulation == "Classic Chrome" && link.verificationReads == 2 &&
          link.writes.map(\.0) == [0x500A, 0xD270] && link.writes.map(\.1) == [Data([1,128]), Data([11,0])] &&
          !link.unexpected)
    let refused = StatusTestLink()
    refused.apply = false
    let unconfirmed = try? await refused.status.set(film, to: "REALA ACE")
    check("Fuji never retries an unconfirmed simulation write",
          unconfirmed == nil && refused.writes.count == 1 && refused.verificationReads == 5 && !refused.unexpected)
}
