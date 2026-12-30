import Foundation

/// X-S20 movie commands on a verified, serialized USB session. The camera's
/// elapsed timer lags both transitions. D22E remains 1 throughout a movie.
@MainActor struct FujiMovie: CameraMovie {
    private enum Gesture: UInt16 { case start = 0x0804, stop = 0x0080 }
    private static let unconfirmedStop = TetherError(
        "Couldn’t confirm a stop. Check the camera now and stop recording there if needed."
    )
    private let usb: any TetherTransport
    private let interval: Duration

    init(usb: any TetherTransport, interval: Duration = .milliseconds(250)) {
        self.usb = usb
        self.interval = interval
    }

    func available() async throws -> Bool {
        let data = try await usb.send(0x1014, [0xD208]).data
        var d = FujiReader(data)
        guard try d.take(UInt16.self) == 0xD208, try d.take(UInt16.self) == 4,
              try d.take(UInt8.self) == 1 else { return false }
        _ = try d.take(UInt16.self) // factory value
        _ = try d.take(UInt16.self) // previously selected gesture
        guard try d.take(UInt8.self) == 2 else { return false }
        let count = Int(try d.take(UInt16.self))
        guard (2...128).contains(count), data.count - d.index == 2 * count else { return false }
        let choices = Set(try (0..<count).map { _ in try d.take(UInt16.self) })
        return choices.count == count && choices.contains(Gesture.start.rawValue) && choices.contains(Gesture.stop.rawValue)
    }

    private func seconds(_ code: UInt32) async throws -> Int {
        let data = try await usb.send(0x1015, [code]).data
        var r = FujiReader(data)
        let parts = try r.string().split(separator: ":", omittingEmptySubsequences: false)
        guard r.index == data.count, parts.count == 3, parts.allSatisfy({
            $0.utf8.count == 2 && $0.utf8.allSatisfy { (48...57).contains($0) }
        }), let h = Int(parts[0]), let m = Int(parts[1]), let s = Int(parts[2]),
              m < 60, s < 60 else { throw FujiReader.invalid }
        return h * 3600 + m * 60 + s
    }

    func elapsed() async throws -> Int {
        guard try await usb.send(0x1015, [0xD22E]).data == Data([1,0]) else {
            throw TetherError("Check the X-S20’s movie mode and recording indicator.")
        }
        return try await seconds(0xD284)
    }

    // On this body, a new movie can report zero for about 1.5 seconds.
    /// Reopening USB does not imply that a take ended. The camera's mode flag
    /// stays unchanged during a movie and a single zero may be a delayed start.
    func reconcile() async throws -> Int {
        for sample in 0...8 {
            if sample > 0 { try await Task.sleep(for: interval) }
            let seconds = try await elapsed()
            if seconds > 0 { return seconds }
        }
        return 0
    }

    // This is the only path to InitiateCapture. Never trigger with a still
    // gesture, a guessed value or an unconfirmed arm. Never repeat the trigger.
    private func trigger(_ gesture: Gesture) async throws {
        let bytes = withUnsafeBytes(of: gesture.rawValue.littleEndian) { Data($0) }
        do { _ = try await usb.send(0x1016, [0xD208], out: bytes) }
        catch {
            // A failed start arm is terminal. For stop, check whether a lost
            // acknowledgement still left the exact stop gesture armed.
            guard gesture == .stop else { throw error }
        }
        guard try await usb.send(0x1015, [0xD208]).data == bytes else {
            throw TetherError("The camera did not confirm the movie command. No trigger sent.")
        }
        // A missing reply cannot tell us whether the trigger took effect.
        // The caller must verify the camera timer even after a USB error.
        _ = try? await usb.send(0x100E, [0,0])
    }

    func start() async throws -> Int {
        try Task.checkCancellation()
        guard try await reconcile() == 0 else { throw TetherError("The camera’s movie timer is already running.") }
        guard try await seconds(0xD285) > 0 else { throw TetherError("No movie time remaining. Check the memory card.") }
        guard try await available() else { throw TetherError("Movie controls are unavailable on this camera.") }
        try await FujiPreview.checkIdle(usb)
        try Task.checkCancellation()
        // Once arming begins, finish verification and any necessary cleanup
        // even if the view or task that requested recording is cancelled.
        return try await Task { @MainActor in
            try await trigger(.start)
            for _ in 0..<16 {
                try await Task.sleep(for: interval)
                if let time = try? await elapsed(), time > 0 { return time }
            }
            try await stopAndVerify()
            throw TetherError("Movie start was unconfirmed. A stop was sent and the timer returned to zero. Check the camera.")
        }.value
    }

    func stop() async throws {
        try await Task { @MainActor in
            // A manual stop may have finished while a request was queued.
            do {
                if try await reconcile() == 0 { return }
            } catch { throw Self.unconfirmedStop }
            try await stopAndVerify()
        }.value
    }

    private func stopAndVerify() async throws {
        // Use the stop gesture verified before recording. A second descriptor
        // query during a take could block the one opportunity to stop.
        do { try await trigger(.stop) } catch { throw Self.unconfirmedStop }
        var zeroes = 0
        for _ in 0..<16 {
            try await Task.sleep(for: interval)
            zeroes = (try? await elapsed()) == 0 ? zeroes + 1 : 0
            if zeroes == 3 { return }
        }
        throw Self.unconfirmedStop
    }
}
