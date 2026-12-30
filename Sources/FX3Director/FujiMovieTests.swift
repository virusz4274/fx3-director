import Foundation

private func movieTime(_ value: String) -> Data {
    Data([UInt8(value.utf16.count + 1)] + (value + "\0").utf16.flatMap { [UInt8($0 & 255), UInt8($0 >> 8)] })
}

@MainActor private final class MovieWire: TetherTransport {
    static let start = Data([4,8]), stop = Data([128,0])
    static let zero = movieTime("00:00:00"), running = movieTime("00:00:01")
    var descriptor = Data([8,210,4,0,1, 4,3, 4,3, 2,3,0, 4,3, 4,8, 128,0])
    var status = Data([1,0]), remaining = movieTime("05:06:50")
    var previewHandles = Data([0,0,0,0])
    var before: [Data] = []
    var during: [Data?] = [MovieWire.running]
    var after: [Data?] = [MovieWire.zero]
    var unexpected = false, loseTriggerReplies = false
    var loseArmReply: Data?, corruptArm: Data?
    var onArm: (() -> Void)?
    var arms: [Data] = [], triggers: [Data] = []
    var descriptorReads = 0, duringReads = 0, afterReads = 0
    private var confirmed: Data?
    var movie: FujiMovie { FujiMovie(usb: self, interval: .zero) }

    func send(_ opcode: UInt16, _ params: [UInt32], out: Data?) async throws -> TetherReply {
        func reply(_ data: Data) -> TetherReply { TetherReply(data: data, id: 1) }
        func next(_ values: inout [Data?]) throws -> Data {
            let value = values.count > 1 ? values.removeFirst() : values.first ?? nil
            guard let value else { throw TetherError("Timer read failed") }
            return value
        }
        switch (opcode, params, out) {
        case (0x1004, [], nil): return reply(Data([1,0,0,0,2,0,0,16]))
        case (0x1007, [0x10000002,0,0], nil): return reply(previewHandles)
        case (0x1014, [0xD208], nil):
            descriptorReads += 1
            return reply(descriptor)
        case (0x1015, [0xD22E], nil): return reply(status)
        case (0x1015, [0xD285], nil): return reply(remaining)
        case (0x1015, [0xD284], nil):
            if triggers.last == Self.stop { afterReads += 1; return reply(try next(&after)) }
            if triggers.last == Self.start { duringReads += 1; return reply(try next(&during)) }
            return reply(before.isEmpty ? Self.zero : before.removeFirst())
        case (0x1016, [0xD208], let data?) where data == Self.start || data == Self.stop:
            confirmed = nil
            arms.append(data)
            onArm?()
            if loseArmReply == data { throw TetherError("Lost arm acknowledgement") }
            return reply(Data())
        case (0x1015, [0xD208], nil) where !arms.isEmpty:
            if corruptArm == arms.last { return reply(Data([4,3])) } // still shutter
            confirmed = arms.last
            return reply(confirmed ?? Data())
        case (0x100E, [0,0], nil) where confirmed != nil:
            if let confirmed { triggers.append(confirmed) }
            confirmed = nil
            if loseTriggerReplies { throw TetherError("Lost trigger acknowledgement") }
            return reply(Data())
        default:
            unexpected = true
            throw TetherError("Unexpected camera command")
        }
    }
}

@MainActor func checkFujiMovie(_ check: (String, Bool) -> Void) async {
    let start = MovieWire.start, stop = MovieWire.stop
    let zero = MovieWire.zero, running = MovieWire.running
    do {
        let wire = MovieWire()
        wire.before = Array(repeating: zero, count: 6) + [running]
        let observed = try? await wire.movie.reconcile()
        check("Reconnection waits out a delayed camera timer without arming any gesture",
              observed == 1 && wire.arms.isEmpty && wire.triggers.isEmpty && wire.descriptorReads == 0 && !wire.unexpected)
    }
    do {
        let wire = MovieWire()
        let supported = try? await wire.movie.available()
        wire.before = [movieTime("01:02:03")]
        let elapsed = try? await wire.movie.elapsed()
        check("Fuji movie checks capabilities and reads seconds without writing",
              supported == true && elapsed == 3723 && wire.arms.isEmpty && !wire.unexpected)
    }

    @MainActor func reject(_ name: String, _ prepare: (MovieWire) -> Void) async {
        let wire = MovieWire()
        prepare(wire)
        let result = try? await wire.movie.start()
        check("Fuji movie rejects " + name,
              result == nil && wire.arms.isEmpty && wire.triggers.isEmpty && !wire.unexpected)
    }
    await reject("a locked release") { $0.descriptor[4] = 0 }
    await reject("another property") { $0.descriptor[0] = 9 }
    await reject("a signed descriptor") { $0.descriptor[2] = 3 }
    await reject("a non-enumerated descriptor") { $0.descriptor[9] = 1 }
    await reject("a missing movie start") { $0.descriptor[14] = 0 }
    await reject("a missing movie stop") { $0.descriptor[16] = 0 }
    await reject("a truncated list") { $0.descriptor.removeLast() }
    await reject("trailing descriptor bytes") { $0.descriptor.append(0) }
    await reject("an invalid status") { $0.status = Data([2,0]) }
    await reject("an active recording") { $0.before = [running] }
    await reject("an occupied preview slot after reconnect") { $0.previewHandles = Data([1,0,0,0,1,0,0,128]) }
    await reject("an invalid preview handle list") { $0.previewHandles = Data([1,0,0,0]) }
    await reject("a recent recording with a delayed timer") { $0.before = Array(repeating: zero, count: 6) + [running] }
    await reject("no time remaining") { $0.remaining = zero }
    await reject("invalid minutes") { $0.remaining = movieTime("01:60:00") }
    await reject("invalid seconds") { $0.before = [movieTime("00:00:60")] }
    await reject("a shortened timer") { $0.before = [movieTime("0:00:00")] }
    await reject("extra timer bytes") { $0.before = [zero + Data([0])] }

    for lost in [false,true] {
        let wire = MovieWire()
        if lost { wire.loseArmReply = start } else { wire.corruptArm = start }
        let result = try? await wire.movie.start()
        check("Fuji movie withholds an unverified start, lost reply \(lost)",
              result == nil && wire.arms == [start] && wire.triggers.isEmpty && !wire.unexpected)
    }

    for lost in [false,true] {
        let wire = MovieWire()
        wire.loseTriggerReplies = lost
        if lost { wire.loseArmReply = stop }
        wire.during = [zero,zero,nil,zero,zero,zero,running]
        wire.after = [running,running,running,running,running,running,zero,zero,nil,zero,zero,zero]
        let began = try? await wire.movie.start()
        let ended: Void? = try? await wire.movie.stop()
        check("Fuji movie waits for the timer across both transitions, lost replies \(lost)",
              began == 1 && ended != nil && wire.duringReads >= 7 && wire.afterReads == 12 &&
              wire.arms == [start,stop] && wire.triggers == [start,stop] && wire.descriptorReads == 1 && !wire.unexpected)
    }

    do {
        let wire = MovieWire()
        let job = Task { try await wire.movie.start() }
        wire.onArm = { job.cancel() }
        let result = try? await job.value
        wire.onArm = nil
        check("Fuji movie finishes an armed start after caller cancellation",
              job.isCancelled && result == 1 && wire.arms == [start] && wire.triggers == [start] && !wire.unexpected)
    }

    for badStop in [false,true] {
        let wire = MovieWire()
        wire.during = [nil,zero]
        if badStop { wire.corruptArm = stop }
        let result = try? await wire.movie.start()
        check("Fuji movie attempts one safe stop on an uncertain start, wrong stop arm \(badStop)",
              result == nil && wire.arms == [start,stop] && wire.triggers == (badStop ? [start] : [start,stop]) &&
              wire.duringReads == 16 && !wire.unexpected)
    }

    do {
        let wire = MovieWire()
        let idle: Void? = try? await wire.movie.stop()
        check("Fuji movie skips a stop in stable standby", idle != nil && wire.arms.isEmpty && !wire.unexpected)
        wire.status = Data()
        do {
            try await wire.movie.stop()
            check("Fuji movie warns when camera status is lost", false)
        } catch {
            check("Fuji movie warns when camera status is lost",
                  error.localizedDescription.contains("Check the camera") && wire.arms.isEmpty && !wire.unexpected)
        }
    }

    do {
        let wire = MovieWire()
        wire.after = [running]
        _ = try? await wire.movie.start()
        let stopped: Void? = try? await wire.movie.stop()
        check("Fuji movie reports an unconfirmed stop without resending",
              stopped == nil && wire.arms == [start,stop] && wire.triggers == [start,stop] && !wire.unexpected)
    }
}
