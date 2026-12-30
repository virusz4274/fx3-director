import Foundation
import StudioCore

extension LEDLYDSetting {
    var patch: LightPatch {
        var colour = kelvin.map(LightColour.white)
        if let hue, let saturation { colour = .hsi(hue: hue, saturation: saturation) }
        return .init(brightness: Double(brightness), colour: colour)
    }
}

extension LEDLYDController {
    var lightCapabilities: LightCapabilities {
        .init(intensity: 1...100, kelvin: supportsWhite ? kelvinRange : nil, kelvinStep: 100,
              hue: supportsColour ? 0...360 : nil)
    }

    var endpoint: LightEndpoint? {
        guard let device, let reading else { return nil }
        return LightEndpoint(session: SessionID(device: DeviceID("ledlyd.\(device.id.uuidString)"), generation: generation),
                             name: device.name, reading: reading.setting.patch, capabilities: lightCapabilities,
                             blocked: phase == .ready ? nil : "The lamp is busy.")
    }
}

extension LEDLYDRig: LightSession {
    var endpoints: [LightEndpoint] { lamps.compactMap(\.endpoint) }

    func apply(_ change: LightPatch, to target: LightEndpoint,
               permitted: @escaping @MainActor () -> Bool) async throws -> LightReceipt {
        try target.validate(change)
        guard let lamp = lamps.first(where: { $0.endpoint == target }), var setting = lamp.reading?.setting,
              lamp.sceneAllowed == nil, !lamp.isLocked(), permitted() else {
            throw LightingError("LEDLYD disconnected, changed or locked.")
        }
        if let level = change.brightness { setting.brightness = Int(level) }
        switch change.colour {
        case .white(let k): setting = .init(brightness: setting.brightness, kelvin: k)
        case .hsi(let h, let s): setting = .init(brightness: setting.brightness, hue: h, saturation: s)
        case nil: break
        default: throw LightingError("Unsupported LEDLYD mode.")
        }
        // The controller compares the entire packet before writing, verifies
        // changes with read-only retries, and never replays after link loss.
        lamp.sceneAllowed = permitted
        defer { if lamp.generation == target.session.generation { lamp.sceneAllowed = nil } }
        if setting == lamp.reading?.setting {
            await lamp.refresh()
        } else if let worker = lamp.adjust(setting, fromScene: true) {
            await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        } else { throw LightingError("LEDLYD edit refused.") }
        guard let after = lamp.endpoint, target.session == after.session else {
            return .init(.unknown, detail: "Connection lost. Check the lamp before changing it.")
        }
        guard lamp.reading?.setting == setting else {
            return .init(.failed, observed: after, detail: "LEDLYD reported a different setting.")
        }
        return .init(.confirmed, observed: after, detail: "Confirmed by LEDLYD.")
    }

    func close() { disconnectAll() }
}
