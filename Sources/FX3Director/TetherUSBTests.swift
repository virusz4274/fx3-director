import Foundation

/// Exercise wire framing and delayed completions without creating a device browser.
@MainActor func checkTetherUSB(_ check: (String, Bool) -> Void) {
    let payload = Data([0x90, 0x01, 0, 0])
    let response = Data([12, 0, 0, 0, 3, 0, 1, 0x20, 0x78, 0x56, 0x34, 0xF2])
    let reply = try? TetherReply.decode(payload, response: response)
    check("USB preserves the camera transaction ID and payload",
          reply?.id == 0xF2345678 && reply?.data == payload)

    func accepts(_ bytes: Data) -> Bool {
        (try? TetherReply.decode(payload, response: bytes)) != nil
    }
    check("USB rejects every truncated response", response.indices.allSatisfy { !accepts(response.prefix($0)) })
    var wrongLength = response
    wrongLength[0] = 16
    var wrongKind = response
    wrongKind[4] = 1
    check("USB rejects inconsistent lengths and command packets", !accepts(wrongLength) && !accepts(wrongKind))

    var refused = response
    refused[6] = 0x19
    do {
        _ = try TetherReply.decode(payload, response: refused)
        check("USB reports refusal", false)
    } catch {
        check("USB reports refusal", error.localizedDescription.contains("0x2019"))
    }

    func parameterBytes(_ count: Int) -> Data {
        var packet = response + Data(repeating: 0, count: count)
        packet[0] = UInt8(packet.count)
        return packet
    }
    check("USB accepts up to five response parameters",
          (0...5).allSatisfy { accepts(parameterBytes($0 * 4)) })
    check("USB rejects partial and extra parameters", !accepts(parameterBytes(1)) && !accepts(parameterBytes(24)))

    var requests = TetherRequests()
    do {
        let first = try requests.begin()
        check("USB serializes commands", (try? requests.begin()) == nil)
        check("USB accepts one completion", requests.finish(first) && !requests.finish(first))
        let second = try requests.begin()
        check("USB ignores late responses without losing the next command",
              !requests.finish(first) && requests.finish(second))
    } catch {
        check("USB request tracking", false)
    }
}
