import Foundation
import Combine

/// A driver supplies only settings available in the current camera mode.
struct CameraReadout: Identifiable, Equatable {
    let id: String
    let title: String
    let value: String
    var choices: [String] = []
}

@MainActor protocol TetherCamera: AnyObject {
    func open() async throws
    func readings() async throws -> [CameraReadout]
    func set(_ field: CameraReadout, to requested: String) async throws -> String
    func close() async throws
}

extension TetherCamera {
    func set(_ field: CameraReadout, to requested: String) async throws -> String {
        throw TetherError("This setting is read-only.")
    }
}

struct TetherEdit {
    let field: CameraReadout
    let target: String
}

struct TetherModel {
    let name: String
    let setup: String
    let make: @MainActor () -> any TetherCamera
}

@MainActor final class DemoTetherCamera: TetherCamera {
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
            var refresh = ContinuousClock.now
            while phase != .closing {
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
                try await Task.sleep(for: .milliseconds(80))
            }
        } catch {
            problem = error.localizedDescription
        }
        phase = .closing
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
