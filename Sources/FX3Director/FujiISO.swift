import Foundation

/// Movie ISO on the X-S20 with firmware 3.30. The session owner verifies the
/// body and serializes this operation with preview and other camera traffic.
@MainActor struct FujiISO {
    private static let property: UInt32 = 0xD242
    private static let auto: Int32 = -10
    private static let known: Set<Int32> = [
        auto, 160, 200, 250, 320, 400, 500, 640, 800, 1000, 1250, 1600, 2000,
        2500, 3200, 4000, 5000, 6400, 8000, 10000, 12800, 25600
    ]
    private let usb: any TetherTransport
    private let settleDelay: Duration

    init(usb: any TetherTransport, settleDelay: Duration = .milliseconds(160)) {
        self.usb = usb
        self.settleDelay = settleDelay
    }

    private static func label(_ value: Int32) -> String {
        value == auto ? "Auto" : String(value)
    }

    private func current() async throws -> Int32 {
        let data = try await usb.send(0x1015, [Self.property]).data
        var reader = FujiReader(data)
        let value = try reader.take(Int32.self)
        guard reader.index == data.count, Self.known.contains(value) else {
            throw TetherError("Couldn’t read the current movie ISO.")
        }
        return value
    }

    private func settings() async throws -> (value: Int32, choices: [Int32]) {
        let data = try await usb.send(0x1014, [Self.property]).data
        var reader = FujiReader(data)
        guard try reader.take(UInt16.self) == UInt16(Self.property),
              try reader.take(UInt16.self) == 5, // PTP signed 32-bit integer
              try reader.take(UInt8.self) == 1 else {
            throw TetherError("Movie ISO is unavailable or locked on the camera.")
        }
        _ = try reader.take(Int32.self) // factory default
        let value = try reader.take(Int32.self)
        let unsupported = TetherError("The camera returned unfamiliar movie ISO choices.")
        guard try reader.take(UInt8.self) == 2 else { throw unsupported }
        let count = Int(try reader.take(UInt16.self))
        guard count <= Self.known.count, data.count - reader.index == count * 4 else { throw unsupported }
        let choices = try (0..<count).map { _ in try reader.take(Int32.self) }
        let unique = Set(choices)
        guard unique.count == count, unique.isSubset(of: Self.known), unique.contains(value) else { throw unsupported }
        guard try await current() == value else {
            throw TetherError("The camera’s ISO changed. Refresh and choose again.")
        }
        return (value, choices)
    }

    func options() async throws -> [String] {
        try await settings().choices.map(Self.label)
    }

    func set(_ requested: String, expecting expected: String, onSend: CameraWriteCheck? = nil) async throws -> String {
        try Task.checkCancellation()
        try await FujiCamera.checkStandby(usb)
        let (value, choices) = try await settings()
        guard Self.label(value) == expected else {
            throw TetherError("ISO is now \(Self.label(value)). Refresh and choose again.")
        }
        guard let target = choices.first(where: { Self.label($0) == requested }) else {
            throw TetherError("That ISO isn’t available in the current movie mode.")
        }
        if target == value { return Self.label(value) }
        try Task.checkCancellation()
        let bytes = withUnsafeBytes(of: target.littleEndian) { Data($0) }
        // An error can arrive after the camera accepted the command. Send it
        // exactly once, then use only fresh reads to decide what happened.
        try onSend?()
        _ = try? await usb.send(0x1016, [Self.property], out: bytes)
        for _ in 0..<5 {
            try await Task.sleep(for: settleDelay)
            if let observed = try? await current(), observed == target {
                return Self.label(observed)
            }
        }
        throw TetherError("Couldn’t confirm the ISO change. Check the camera and refresh.")
    }
}
