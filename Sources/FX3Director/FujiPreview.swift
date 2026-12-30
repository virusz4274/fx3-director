import Foundation
import ImageIO

/// For the X-S20 after the caller has verified the body, firmware and movie standby.
/// Its live store holds one volatile JPEG until the host consumes it.
@MainActor final class FujiPreview: CameraStream {
    private static let store: UInt32 = 0x10000002
    private static let slot: UInt32 = 0x80000001
    private let usb: any TetherTransport
    private var startID: UInt32?
    private var previous: Data?
    private var readFailed = false
    private var busy = false
    private var drained: CheckedContinuation<Void, Never>?
    private var stopping: Task<Void, Error>?
    var active: Bool { startID != nil }

    init(usb: any TetherTransport) { self.usb = usb }

    func start() async throws {
        guard !active, !busy, stopping == nil else { throw TetherError("Preview is already in use.") }
        busy = true
        defer { finishOperation() }
        try await FujiCamera.checkStandby(usb)
        try await Self.checkIdle(usb)
        try Task.checkCancellation()
        guard stopping == nil else { throw CancellationError() }
        // ImageCaptureCore can renumber transactions. Stop needs the camera's reply ID.
        startID = try await usb.send(0x101C, [0, 0]).id
        readFailed = false
    }

    /// A previous session can leave an occupied slot even after reconnect.
    /// Never adopt or release it, and never begin a movie over it.
    static func checkIdle(_ usb: any TetherTransport) async throws {
        let data = try await usb.send(0x1004).data
        var reader = FujiReader(data)
        let stores = try reader.array(UInt32.self)
        guard reader.index == data.count, stores.contains(Self.store) else {
            throw TetherError("The X-S20 preview buffer is unavailable. Check USB tethering mode.")
        }
        guard try await !frameReady(usb) else {
            throw TetherError("The X-S20 preview buffer is busy. Close other tethering apps. If the camera is idle and the card light is off, restart the camera.")
        }
    }

    func next() async throws -> CGImage? {
        guard active, stopping == nil else { return nil }
        guard !busy else { throw TetherError("A preview frame is already being read.") }
        guard !readFailed else { throw Self.invalidFrame }
        busy = true
        defer { finishOperation() }
        do { return try await readFrame() }
        catch {
            // A lost release reply leaves the slot's ownership uncertain.
            readFailed = true
            throw error
        }
    }

    private func readFrame() async throws -> CGImage? {
        guard try await Self.frameReady(usb) else { return nil }
        let info = try await usb.send(0x1008, [Self.slot]).data
        var reader = FujiReader(info)
        guard try reader.take(UInt32.self) == Self.store,
              try reader.take(UInt16.self) == 0x3801, // EXIF JPEG
              try reader.take(UInt16.self) == 0 else { throw Self.invalidFrame }
        let length = Int(try reader.take(UInt32.self))
        guard (64...4_194_304).contains(length) else { throw Self.invalidFrame }
        let bytes = try await usb.send(0x1009, [Self.slot]).data
        guard bytes.count == length else { throw Self.invalidFrame }
        let image = try await Task.detached(priority: .userInitiated) {
            try Self.decode(bytes)
        }.value

        // PTP DeleteObject releases this verified volatile slot. Never pass a
        // caller-provided handle. Even duplicate frames need exactly one release.
        _ = try await usb.send(0x100B, [Self.slot, 0])
        guard bytes != previous, stopping == nil else { return nil }
        previous = bytes
        return image
    }

    private static func frameReady(_ usb: any TetherTransport) async throws -> Bool {
        let data = try await usb.send(0x1007, [Self.store, 0, 0]).data
        guard data.count == 4 || data.count == 8 else { throw Self.invalidFrame }
        var reader = FujiReader(data)
        let handles = try reader.array(UInt32.self)
        guard reader.index == data.count, handles.isEmpty || handles == [Self.slot] else {
            throw Self.invalidFrame
        }
        return !handles.isEmpty
    }

    private nonisolated static var invalidFrame: TetherError {
        TetherError("The X-S20 sent an unexpected preview frame. Reconnect the camera and try again.")
    }

    private nonisolated static func decode(_ bytes: Data) throws -> CGImage {
        guard bytes.starts(with: [0xff, 0xd8]), bytes.suffix(2) == Data([0xff, 0xd9]),
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.jpeg",
              CGImageSourceGetCount(source) == 1,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = info[kCGImagePropertyPixelWidth as String] as? Int,
              let height = info[kCGImagePropertyPixelHeight as String] as? Int,
              (1...2048).contains(width), (1...1536).contains(height),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              image.width == width, image.height == height,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw invalidFrame }
        return image
    }

    private func finishOperation() {
        busy = false
        drained?.resume()
        drained = nil
    }

    // A window close can overlap an in-flight USB operation. Drain it before
    // stopping, so an older frame can never release a newer session's slot.
    func stop() async throws {
        if let stopping { return try await stopping.value }
        guard active || busy else { return }
        let task = Task {
            if busy { await withCheckedContinuation { drained = $0 } }
            guard let id = startID else { return }
            defer { startID = nil; previous = nil }
            _ = try await usb.send(0x1018, [id])
            guard try await !Self.frameReady(usb) else {
                throw TetherError("The X-S20 preview buffer is still in use. Reconnect the camera.")
            }
        }
        stopping = task
        try await task.value
        stopping = nil
    }
}
