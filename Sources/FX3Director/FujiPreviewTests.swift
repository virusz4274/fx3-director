import Foundation
import ImageIO

// Synthetic packets and images only. The literal addresses here are independent
// of the implementation, so an accidental change to a storage ID fails the test.
@MainActor private final class PreviewWire: TetherTransport {
    static let empty = Data([0, 0, 0, 0])
    static let one = Data([1, 0, 0, 0, 1, 0, 0, 128])
    var status = Data([1, 0])
    var stores = Data([2, 0, 0, 0, 1, 0, 0, 16, 2, 0, 0, 16])
    var handles = empty
    var info = Data()
    var jpeg = Data()
    var busyAfterStop = false
    var duringJPEG: (@MainActor () async -> Void)?
    var fail: UInt16?
    var commands: [UInt16] = []
    var safe = true

    func frame(_ bytes: Data) {
        handles = Self.one
        jpeg = bytes
        info = Data([2, 0, 0, 16, 1, 56, 0, 0]) + withUnsafeBytes(of: UInt32(bytes.count).littleEndian) { Data($0) }
    }

    func send(_ opcode: UInt16, _ params: [UInt32], out: Data?) async throws -> TetherReply {
        commands.append(opcode)
        let data: Data
        let expected: [UInt32]
        switch opcode {
        case 0x1015 where params == [0xD22E]: expected = [0xD22E]; data = status
        case 0x1015: expected = [0xD284]; data = Data([9,48,0,48,0,58,0,48,0,48,0,58,0,48,0,48,0,0,0])
        case 0x1004: expected = []; data = stores
        case 0x1007: expected = [0x10000002, 0, 0]; data = handles
        case 0x101C: expected = [0, 0]; data = Data()
        case 0x1008: expected = [0x80000001]; data = info
        case 0x1009: expected = [0x80000001]; data = jpeg
        case 0x100B: expected = [0x80000001, 0]; data = Data()
        case 0x1018: expected = [0x12345678]; data = Data()
        default: safe = false; throw TetherError("Unexpected command")
        }
        guard out == nil, params == expected else { safe = false; throw TetherError("Unexpected parameters") }
        if fail == opcode { throw TetherError("Simulated USB error") }
        if opcode == 0x1009, let callback = duringJPEG {
            duringJPEG = nil
            await callback()
        }
        if opcode == 0x100B || (opcode == 0x1018 && !busyAfterStop) { handles = Self.empty }
        return TetherReply(data: data, id: opcode == 0x101C ? 0x12345678 : 91)
    }
}

private func previewJPEG(_ width: Int, _ height: Int) throws -> Data {
    let bytes = NSMutableData()
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
          let destination = CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil) else {
        throw TetherError("Cannot prepare a test JPEG.")
    }
    context.setFillColor(gray: 0.4, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    guard let image = context.makeImage() else { throw TetherError("Cannot draw a test image.") }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw TetherError("Cannot encode a test JPEG.") }
    return bytes as Data
}

@MainActor func checkFujiPreview(_ check: (String, Bool) -> Void) async {
    let standby: [UInt16] = [0x1015, 0x1015]
    let start: [UInt16] = standby + [0x1004, 0x1007, 0x101C]
    let frame: [UInt16] = [0x1007, 0x1008, 0x1009, 0x100B]
    let stop: [UInt16] = [0x1018, 0x1007]
    guard let first = try? previewJPEG(32, 24) else { check("Fuji creates a synthetic preview", false); return }

    do {
        let wire = PreviewWire()
        let preview = FujiPreview(usb: wire)
        try await preview.stop()
        let idle = try await preview.next()
        check("Fuji idle preview sends nothing", !preview.active && idle == nil && wire.commands.isEmpty)
        try await preview.start()
        let restarted: Void? = try? await preview.start()
        check("Fuji starts once after checking the live store", restarted == nil && preview.active && wire.commands == start)
        let empty = try await preview.next()
        check("Fuji waits for a frame without requesting an object", empty == nil && wire.commands == start + [0x1007])
        wire.frame(first)
        let image = try await preview.next()
        check("Fuji decodes and releases a single verified frame",
              image?.width == 32 && image?.height == 24 && wire.commands == start + [0x1007] + frame && wire.safe)
        wire.frame(first)
        let duplicate = try await preview.next()
        wire.frame(try previewJPEG(48, 32))
        let fresh = try await preview.next()
        check("Fuji consumes duplicates without refreshing the displayed frame",
              duplicate == nil && fresh?.width == 48 && wire.commands.suffix(8) == frame + frame)
        try await preview.stop()
        try await preview.stop()
        check("Fuji stops once with the returned transaction ID and checks for an empty slot",
              !preview.active && wire.commands == start + [0x1007] + frame + frame + frame + stop && wire.safe)
        try await preview.start()
        wire.frame(try previewJPEG(48, 32))
        let again = try await preview.next()
        try await preview.stop()
        check("Fuji clears duplicate detection between sessions", again?.width == 48 && wire.safe)
    } catch { check("Fuji preview lifecycle", false) }

    do {
        let wire = PreviewWire()
        let preview = FujiPreview(usb: wire)
        try await preview.start()
        wire.frame(first)
        var closing: Task<Void, Error>?
        wire.duringJPEG = {
            await withCheckedContinuation { received in
                closing = Task { @MainActor in
                    received.resume()
                    try await preview.stop()
                }
            }
        }
        let result = try await preview.next()
        try await closing?.value
        check("Fuji finishes a pending release before stopping and discards the late frame",
              !preview.active && result == nil && wire.commands == start + frame + stop && wire.safe)
    } catch { check("Fuji overlapping stop", false) }

    func rejectStart(_ reason: String, _ expected: [UInt16], _ edit: (PreviewWire) -> Void) async {
        let wire = PreviewWire()
        edit(wire)
        let preview = FujiPreview(usb: wire)
        do { try await preview.start(); check("Fuji refuses \(reason)", false) }
        catch { check("Fuji refuses \(reason)", !preview.active && wire.commands == standby + expected && wire.safe) }
    }
    await rejectStart("unexpected standby status", []) { $0.status = Data([0, 0]) }
    await rejectStart("missing live store", [0x1004]) { $0.stores = Data([1,0,0,0, 1,0,0,16]) }
    await rejectStart("truncated store list", [0x1004]) { $0.stores.removeLast() }
    await rejectStart("trailing store bytes", [0x1004]) { $0.stores.append(0) }
    await rejectStart("occupied preview slot", [0x1004, 0x1007]) { $0.handles = PreviewWire.one }
    await rejectStart("failed start request", Array(start.dropFirst(standby.count))) { $0.fail = 0x101C }

    func rejectFrame(_ reason: String, _ calls: Int, _ edit: (PreviewWire) -> Void) async {
        let wire = PreviewWire()
        let preview = FujiPreview(usb: wire)
        do {
            try await preview.start()
            wire.frame(first)
            edit(wire)
            do { _ = try await preview.next(); check("Fuji refuses \(reason)", false) }
            catch {
                _ = try? await preview.next() // an ambiguous result must never cause a second release
                try await preview.stop()
                check("Fuji refuses \(reason)", wire.safe && wire.commands == start + frame.prefix(calls) + stop)
            }
        } catch { check("Fuji error cleanup for \(reason)", false) }
    }

    await rejectFrame("SD handle", 1) { $0.handles[7] = 0 }
    await rejectFrame("wildcard handle", 1) { $0.handles = Data([1,0,0,0, 255,255,255,255]) }
    await rejectFrame("multiple handles", 1) { $0.handles = Data([2,0,0,0, 1,0,0,128, 1,0,0,0]) }
    await rejectFrame("truncated handle list", 1) { $0.handles.removeLast() }
    await rejectFrame("trailing handle bytes", 1) { $0.handles.append(0) }
    await rejectFrame("non-preview storage", 2) { $0.info[0] = 1 }
    await rejectFrame("non-JPEG format", 2) { $0.info[4] = 0 }
    await rejectFrame("protected image", 2) { $0.info[6] = 1 }
    await rejectFrame("truncated metadata", 2) { $0.info.removeLast() }
    await rejectFrame("zero length", 2) { $0.frame(Data()) }
    await rejectFrame("oversized length", 2) { $0.info[11] = 1 }
    await rejectFrame("JPEG length mismatch", 3) { $0.jpeg.append(0) }
    await rejectFrame("missing JPEG start", 3) { $0.jpeg[0] = 0 }
    await rejectFrame("missing JPEG end", 3) { $0.frame(first.dropLast(2)) }
    await rejectFrame("invalid JPEG body", 3) { $0.frame(Data([255, 216]) + Data(count: 64) + Data([255, 217])) }
    for (width, height) in [(2049, 8), (8, 1537)] {
        guard let large = try? previewJPEG(width, height) else { check("Fuji creates a large synthetic JPEG", false); continue }
        await rejectFrame("oversized JPEG \(width) × \(height)", 3) { $0.frame(large) }
    }
    await rejectFrame("failed JPEG read", 3) { $0.fail = 0x1009 }
    await rejectFrame("failed slot release", 4) { $0.fail = 0x100B }

    let wire = PreviewWire()
    let preview = FujiPreview(usb: wire)
    do {
        try await preview.start()
        wire.frame(first)
        wire.busyAfterStop = true
        try await preview.stop()
        check("Fuji reports unconfirmed stop", false)
    } catch {
        try? await preview.stop()
        check("Fuji reports unconfirmed stop without releasing a leftover object",
              !preview.active && wire.commands == start + stop && wire.safe)
    }
}
