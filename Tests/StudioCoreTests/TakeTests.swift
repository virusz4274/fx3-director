import Foundation
import StudioCore
import Testing

private struct TakeFixture {
    let camera = UUID(), obs = UUID()
    let time = Date(timeIntervalSince1970: 100)
    func card(_ since: Date? = nil) -> RecordingRoute {
        .init(destination: .card, camera: camera, recorder: camera, format: "", since: since)
    }
    func stream(_ since: Date? = nil) -> RecordingRoute {
        .init(destination: .obs, camera: camera, recorder: obs, format: "Rant", since: since)
    }
    func take(_ route: RecordingRoute) -> TakeCoordinator {
        TakeCoordinator(route: route, owner: .directed, shotID: UUID(), title: "Test")
    }
}

@Test func pinCountdownDestinationAndCameraGeneration() throws {
    let f = TakeFixture()
    var take = f.take(f.card())
    #expect(throws: CancellationError.self) { try take.arm(current: f.card(), cancelled: true) }
    for next in [TakeFixture().card(), f.stream(), f.card(f.time), nil] {
        #expect(throws: TakeCoordinator.Failure.self) { try take.arm(current: next, cancelled: false) }
    }
    #expect(take.phase == .countdown)
}

@Test func cancellationCannotStopAnotherTakeOrRetryAmbiguousStop() throws {
    let f = TakeFixture()
    for replacement in [f.card(f.time.addingTimeInterval(1)), TakeFixture().card(f.time), nil] {
        var take = f.take(f.card())
        let start = try take.arm(current: f.card(), cancelled: false)
        #expect(start)
        try take.confirm(f.card(f.time), at: f.time, offset: nil)
        #expect(throws: TakeCoordinator.Failure.self) { try take.requestStop(replacement, at: f.time, cancelled: true) }
        #expect(!take.stillRecording(f.card(f.time)))
    }
    var take = f.take(f.card())
    _ = try take.arm(current: f.card(), cancelled: false)
    try take.confirm(f.card(f.time), at: f.time, offset: nil)
    let stop = try take.requestStop(f.card(f.time), at: f.time)
    #expect(stop)
    #expect(throws: TakeCoordinator.Failure.self) { try take.confirmStop(nil, at: f.time) }
    #expect(take.phase == .unknown)
    #expect(throws: TakeCoordinator.Failure.self) { try take.requestStop(f.card(f.time), at: f.time) }
}

@Test func continuousOBSGetsOnlyAMarker() throws {
    let f = TakeFixture()
    var take = f.take(f.stream(f.time))
    let start = try take.arm(current: f.stream(f.time), cancelled: false)
    #expect(!start)
    try take.confirm(f.stream(f.time), at: f.time.addingTimeInterval(17), offset: 17)
    let stop = try take.requestStop(f.stream(f.time), at: f.time.addingTimeInterval(20), explicit: true)
    #expect(!stop)
    #expect(take.record.outcome == .marked)
    #expect(take.record.offset == 17)
    #expect(take.record.outputPath == nil)
}
