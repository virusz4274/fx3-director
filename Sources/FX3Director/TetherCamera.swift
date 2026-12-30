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
    func close() async throws
}

struct TetherModel {
    let name: String
    let setup: String
    let make: @MainActor () -> any TetherCamera
}

@MainActor final class DemoTetherCamera: TetherCamera {
    func open() async throws {}
    func close() async throws {}
    func readings() async throws -> [CameraReadout] {
        [
            .init(id: "iso", title: "ISO", value: "Auto"),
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
    private var session: Task<Void, Never>?

    func connect(_ model: TetherModel, demo: Bool) {
        guard phase == .idle else { return }
        self.demo = demo
        problem = nil
        phase = .connecting
        let camera = demo ? DemoTetherCamera() : model.make()
        session = Task { await run(camera) }
    }

    func disconnect() {
        guard phase != .idle else { return }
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
                if ContinuousClock.now >= refresh {
                    let latest = try await camera.readings()
                    guard phase != .closing else { break }
                    if values != latest { values = latest }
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
        demo = false
        session = nil
        phase = .idle
    }
}
