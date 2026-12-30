import Foundation
import CoreGraphics
import Combine

@MainActor final class DemoTetherCamera: TetherCamera, CameraStream {
    var preview: (any CameraStream)? { self }
    private(set) var active = false
    private var tick = 0

    func start() async throws { active = true }
    func stop() async throws { active = false }
    func next() async throws -> CGImage? {
        try await Task.sleep(for: .milliseconds(50))
        tick += 1
        return Demo.frame(ev: log2((Double(iso) ?? 400) / 400), kelvin: 5600, tick: tick)
    }

    private let simulatedMovie = DemoMovie()
    var movie: (any CameraMovie)? { simulatedMovie }
    private var iso: String { rows.first?.value ?? "Auto" }
    private var rows: [CameraReadout] = [
        .init(id: "iso", title: "ISO", value: "Auto", choices: ["Auto", "200", "400", "800", "1600"]),
        .init(id: "aperture", title: "Aperture", value: "f/2.8", choices: ["f/1.4", "f/2.8", "f/4"]),
        .init(id: "shutter", title: "Shutter", value: "1/60 s", choices: ["1/60 s", "1/80 s", "1/125 s"]),
        .init(id: "whiteBalance", title: "White balance", value: "Kelvin", choices: ["Kelvin", "Auto", "Daylight"]),
        .init(id: "kelvin", title: "Temperature", value: "5600 K", choices: ["3500 K", "4500 K", "5600 K"]),
        .init(id: "compensation", title: "Compensation", value: "+0.00 EV", choices: ["+0.00 EV", "+0.33 EV"]),
        .init(id: "program", title: "Exposure mode", value: "Manual", choices: ["Manual", "Program"]),
        .init(id: "filmSimulation", title: "Film simulation", value: "PROVIA", choices: ["PROVIA", "ETERNA"]),
        .init(id: "focus", title: "Focus mode", value: "AF-C", choices: ["MF", "AF-C"]),
        .init(id: "battery", title: "Battery", value: "80%"),
        .init(id: "remaining", title: "Time remaining", value: "01:30:00")
    ]
    func set(_ field: CameraReadout, to requested: String) async throws -> String {
        guard let index = rows.firstIndex(of: field), field.choices.contains(requested),
              !active else { throw TetherError("Invalid demo setting.") }
        rows[index] = .init(id: field.id, title: field.title, value: requested, choices: field.choices)
        return requested
    }
    func open() async throws {}
    func close() async throws {}
    func readings() async throws -> [CameraReadout] { rows }

    @MainActor private final class DemoMovie: CameraMovie {
        var since: Date?
        func available() async throws -> Bool { true }
        func elapsed() async throws -> Int { since.map { max(1,Int(-$0.timeIntervalSinceNow)) } ?? 0 }
        func start() async throws -> Int { since = Date(); return 1 }
        func stop() async throws { since = nil }
    }
}

/// Keep the fast display updates separate from the settings and menus.
@MainActor final class TetherFrames: ObservableObject {
    var onChange: ((CGImage?) -> Void)?
    @Published private(set) var image: CGImage? { didSet { onChange?(image) } }
    private(set) var stamp = ContinuousClock.now
    private(set) var fps = 0
    private var since = ContinuousClock.now
    private var count = 0

    func push(_ frame: CGImage) {
        stamp = .now
        if image == nil { since = stamp }
        count += 1
        let elapsed = since.duration(to: stamp)
        if elapsed >= .seconds(1) {
            fps = Int((Double(count) / (Double(elapsed.components.seconds) +
                Double(elapsed.components.attoseconds) / 1e18)).rounded())
            since = stamp
            count = 0
        }
        image = frame
    }

    func clear() {
        image = nil
        count = 0
        fps = 0
    }
}

/// One task owns the link from discovery to close. Views request changes
/// synchronously so a refresh never competes with another USB operation.
@MainActor final class TetherController: ObservableObject {
    enum Phase { case idle, connecting, ready, closing }
    @Published private(set) var phase = Phase.idle
    @Published private(set) var values: [CameraReadout] = []
    @Published private(set) var problem: String?
    @Published private(set) var demo = false
    @Published private(set) var applying = false
    @Published private(set) var recordingSince: Date?
    @Published private(set) var canRecord = false
    @Published private(set) var supportsPreview = false
    @Published private(set) var wantsPreview = false
    @Published private(set) var transition: String?
    let frames = TetherFrames()
    private var session: Task<Void, Never>?
    /// The requester may cancel a queued start or its standby checks. Once
    /// armed, the driver completes verification even if preflight is cancelled.
    @MainActor private final class StartRequest {
        var cancelled = false
        var worker: Task<Int, Error>?
        func cancel() { cancelled = true; worker?.cancel() }
        func run(_ movie: any CameraMovie) async throws -> Int {
            guard !cancelled else { throw CancellationError() }
            let task = Task { try await movie.start() }
            worker = task
            defer { worker = nil }
            return try await task.value
        }
    }
    private enum Request { case setting(CameraReadout, String), start(StartRequest), stop }
    private var pending: Request?
    private var result: CheckedContinuation<Void, Error>?

    func connect(_ model: TetherModel, demo: Bool, preview: Bool = true) {
        guard phase == .idle else { return }
        self.demo = demo
        problem = nil
        wantsPreview = preview
        phase = .connecting
        let camera = demo ? DemoTetherCamera() : model.make()
        session = Task { await run(camera) }
    }

    func requestPreview(_ wanted: Bool) {
        wantsPreview = wanted
        if !wanted { frames.clear() }
    }

    func set(_ field: CameraReadout, to target: String) async throws -> String {
        guard recordingSince == nil, values.contains(field), field.choices.contains(target) else {
            throw TetherError("The camera changed or locked this setting.")
        }
        try await submit(.setting(field, target))
        return target
    }

    func record(_ start: Bool) async throws {
        guard canRecord, start == (recordingSince == nil) else {
            throw TetherError("Check recording on the camera.")
        }
        guard start else { try await submit(.stop); return }
        let request = StartRequest()
        try await withTaskCancellationHandler {
            try await submit(.start(request))
        } onCancel: {
            Task { @MainActor in request.cancel() }
        }
    }

    private func submit(_ request: Request) async throws {
        try Task.checkCancellation()
        guard phase == .ready, !applying else { throw TetherError("The camera is busy or disconnected.") }
        applying = true
        switch request {
        case .start: transition = "Starting camera…"
        case .stop: transition = "Stopping camera…"
        case .setting: break
        }
        try await withCheckedThrowingContinuation { continuation in
            pending = request
            result = continuation
        }
    }

    private func complete(_ error: Error? = nil) {
        let waiter = result
        result = nil
        pending = nil
        applying = false
        transition = nil
        if let error { waiter?.resume(throwing: error) } else { waiter?.resume() }
    }

    func disconnect() {
        guard phase != .idle else { return }
        phase = .closing
    }

    func shutdown() async {
        disconnect()
        await session?.value
    }

    private func updateTimer(_ movie: any CameraMovie) async throws {
        let seconds = try await movie.elapsed()
        if seconds > 0 {
            if recordingSince == nil { recordingSince = Date().addingTimeInterval(-Double(seconds)) }
        } else if recordingSince != nil { recordingSince = nil }
    }

    private func execute(_ request: Request, on camera: any TetherCamera) async throws {
        guard camera.preview?.active != true else { throw TetherError("Stop USB preview first.") }
        switch request {
        case .setting(let field, let target):
            guard recordingSince == nil, values.contains(field) else { throw TetherError("Check the current setting.") }
            let observed = try await camera.set(field, to: target)
            values = try await camera.readings()
            guard observed == target, values.contains(where: { $0.id == field.id && $0.value == target }) else {
                throw TetherError("The camera did not confirm the new setting.")
            }
        case .start(let start):
            guard let movie = camera.movie, canRecord else { throw TetherError("Movie controls unavailable.") }
            let seconds = try await start.run(movie)
            recordingSince = Date().addingTimeInterval(-Double(seconds))
        case .stop:
            guard let movie = camera.movie, canRecord else { throw TetherError("Movie controls unavailable.") }
            try await movie.stop()
            recordingSince = nil
        }
    }

    private func run(_ camera: any TetherCamera) async {
        do {
            guard phase == .connecting else { throw CancellationError() }
            try await camera.open()
            let stream = camera.preview
            supportsPreview = stream != nil
            if let movie = camera.movie {
                canRecord = (try? await movie.available()) == true
                try await updateTimer(movie)
            }
            var refresh = ContinuousClock.now
            var timer = ContinuousClock.now
            while phase != .closing {
                // This body cannot reliably stop a movie while USB preview is active.
                if let stream, stream.active, !wantsPreview || pending != nil || recordingSince != nil {
                    frames.clear()
                    try await stream.stop()
                    if phase == .closing { break }
                }
                if let request = pending {
                    pending = nil
                    refresh = .now
                    do {
                        try await execute(request, on: camera)
                        if case .setting = request { refresh = .now + .seconds(1) }
                        complete()
                    } catch is CancellationError {
                        complete(CancellationError())
                    } catch {
                        complete(error)
                        guard case .setting = request else { throw error }
                    }
                    timer = .now
                    continue
                }
                if let movie = camera.movie, ContinuousClock.now >= timer {
                    try await updateTimer(movie)
                    timer = .now + .milliseconds(350)
                    if phase == .closing || pending != nil { continue }
                }
                if recordingSince != nil {
                    if phase == .connecting { phase = .ready }
                    try await Task.sleep(for: .milliseconds(50))
                    continue
                }
                if ContinuousClock.now >= refresh {
                    let latest = try await camera.readings()
                    guard phase != .closing else { break }
                    if values != latest { values = latest }
                    if phase == .connecting { phase = .ready }
                    refresh = .now + .seconds(1)
                }
                guard pending == nil else { continue }
                if let stream, wantsPreview {
                    if !stream.active {
                        try await stream.start()
                        continue
                    }
                    if let frame = try await stream.next() {
                        if phase == .ready, wantsPreview { frames.push(frame) }
                    } else { try await Task.sleep(for: .milliseconds(4)) }
                } else { try await Task.sleep(for: .milliseconds(60)) }
            }
        } catch is CancellationError {} catch {
            problem = error.localizedDescription + " Check recording on the camera before reconnecting."
        }
        phase = .closing
        if result != nil { complete(TetherError(problem ?? "Camera disconnected.")) }
        frames.clear()
        wantsPreview = false
        supportsPreview = false
        do { try await camera.preview?.stop() } catch { problem = problem ?? error.localizedDescription }
        do { try await camera.close() } catch { problem = problem ?? error.localizedDescription }
        recordingSince = nil
        canRecord = false
        values = []
        demo = false
        session = nil
        phase = .idle
    }
}
