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

    private var iso = "Auto"
    func set(_ field: CameraReadout, to requested: String) async throws -> String {
        guard field.id == "iso", field.choices.contains(requested) else { throw TetherError("Invalid demo setting.") }
        iso = requested
        return iso
    }
    func open() async throws {}
    func close() async throws {}
    func readings() async throws -> [CameraReadout] {
        [
            .init(id: "iso", title: "ISO", value: iso, choices: ["Auto", "200", "400", "800", "1600"]),
            .init(id: "aperture", title: "Aperture", value: "f/2.8"),
            .init(id: "shutter", title: "Shutter", value: "1/60 s"),
            .init(id: "whiteBalance", title: "White balance", value: "Kelvin"),
            .init(id: "kelvin", title: "Temperature", value: "5600 K"),
            .init(id: "compensation", title: "Compensation", value: "+0.00 EV"),
            .init(id: "program", title: "Exposure mode", value: "Manual")
        ]
    }
}

/// Keep the fast display updates separate from the settings and menus.
@MainActor final class TetherFrames: ObservableObject {
    @Published private(set) var image: CGImage?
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
    @Published private(set) var proposal: TetherEdit?
    @Published private(set) var applying = false
    let frames = TetherFrames()
    @Published private(set) var supportsPreview = false
    @Published private(set) var wantsPreview = false
    private var pending: TetherEdit?
    private var session: Task<Void, Never>?

    func connect(_ model: TetherModel, demo: Bool) {
        guard phase == .idle else { return }
        self.demo = demo
        problem = nil
        phase = .connecting
        let camera = demo ? DemoTetherCamera() : model.make()
        session = Task { await run(camera) }
    }

    func togglePreview() {
        guard phase == .ready, supportsPreview else { return }
        wantsPreview.toggle()
        if !wantsPreview { frames.clear() }
    }

    func propose(_ field: CameraReadout, to target: String) {
        guard phase == .ready, !applying, values.contains(field),
              field.choices.contains(target), field.value != target else { return }
        problem = nil
        proposal = TetherEdit(field: field, target: target)
    }

    func cancelEdit() { proposal = nil }

    func confirmStandby() {
        guard phase == .ready, let edit = proposal, values.contains(edit.field) else { return }
        proposal = nil
        pending = edit
        applying = true
    }

    func disconnect() {
        guard phase != .idle else { return }
        pending = nil
        proposal = nil
        phase = .closing
    }

    func shutdown() async {
        disconnect()
        await session?.value
    }

    private func run(_ camera: any TetherCamera) async {
        do {
            if phase == .connecting { try await camera.open() }
            let stream = camera.preview
            supportsPreview = stream != nil
            wantsPreview = demo && supportsPreview
            var refresh = ContinuousClock.now
            while phase != .closing {
                if let stream, stream.active, !wantsPreview || pending != nil {
                    frames.clear()
                    try await stream.stop()
                    if phase == .closing { break }
                    refresh = .now
                }
                if let edit = pending {
                    pending = nil
                    do {
                        let observed = try await camera.set(edit.field, to: edit.target)
                        if observed != edit.target { problem = "The camera did not confirm the new value." }
                    } catch { problem = error.localizedDescription }
                    if phase == .closing { break }
                    refresh = .now
                }
                if ContinuousClock.now >= refresh {
                    let latest = try await camera.readings()
                    guard phase != .closing else { break }
                    if let proposal, !latest.contains(proposal.field) {
                        self.proposal = nil
                        problem = "The setting changed on the camera. Choose again."
                    }
                    if values != latest { values = latest }
                    if pending == nil, applying { applying = false }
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
                    } else {
                        try await Task.sleep(for: .milliseconds(4))
                    }
                } else {
                    try await Task.sleep(for: .milliseconds(80))
                }
            }
        } catch {
            problem = error.localizedDescription
        }
        phase = .closing
        frames.clear()
        wantsPreview = false
        supportsPreview = false
        do { try await camera.preview?.stop() }
        catch { problem = error.localizedDescription }
        do { try await camera.close() }
        catch { problem = error.localizedDescription }
        values = []
        pending = nil
        proposal = nil
        applying = false
        demo = false
        session = nil
        phase = .idle
    }
}
