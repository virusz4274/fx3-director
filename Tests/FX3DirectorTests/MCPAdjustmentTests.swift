import Combine
import Foundation
import StudioCore
import Testing
@testable import FX3Director

@MainActor private final class MCPTestLamp: LightSession {
    let device = DeviceID("private-device-\(UUID())")
    var generation: UInt64 = 1
    var current = LightPatch(brightness: 60, colour: .white(5500))
    var writes = 0
    var beforeWrite: (() -> Void)?
    var failure: LightOutcome?
    var endpoints: [LightEndpoint] {
        [.init(session: .init(device: device, generation: generation), name: "private-client-lamp",
               reading: current, capabilities: .init(intensity: 1...100, kelvin: 2700...6500, kelvinStep: 100))]
    }

    func close() {}
    func apply(_ change: LightPatch, to target: LightEndpoint,
               permitted: @escaping @MainActor () -> Bool) async throws -> LightReceipt {
        try #require(target == endpoints.first && permitted())
        await Task.yield()
        beforeWrite?()
        guard permitted() else { throw LightingError("private-client-lock") }
        writes += 1
        if let failure { return .init(failure, detail: "private-client-error") }
        current.brightness = change.brightness ?? current.brightness
        current.colour = change.colour ?? current.colour
        return .init(.confirmed, observed: endpoints.first, detail: "private-client-receipt")
    }
}

@MainActor private func withMCPDemo(_ body: @MainActor (Director, MCPTestLamp) async throws -> Void) async throws {
    let frames = FrameStore(), camera = Camera(frames: frames, simulatedOnly: true)
    let d = Director(camera: camera, frames: frames)
    let lamp = MCPTestLamp()
    d.lighting.register(lamp)
    defer { d.lighting.shutdown() }
    await camera.select(.fuji, demo: true, connect: false)
    camera.wantsLiveView = false
    camera.startDemo()
    do {
        for _ in 0..<150 where !camera.isReady { try await Task.sleep(for: .milliseconds(20)) }
        try #require(camera.isReady && camera.demo && !d.persists)
        try await body(d, lamp)
        #expect(!camera.recording && !d.obs.isReady && d.busy == nil)
    } catch {
        await camera.finish()
        throw error
    }
    await camera.finish()
}

private func publicText(_ value: AIJSON) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
}

@MainActor private func handle(_ snapshot: MCPReadings) throws -> String {
    try #require((snapshot.lights()["lights"] as? [AIJSON])?.first?["handle"] as? String)
}

@Test @MainActor func mcpReadingsRedactNamesAndDoNotReuseHandles() async throws {
    try await withMCPDemo { d, lamp in
        let state = MCPReadings(d), next = MCPReadings(d)
        let id = try handle(state)
        let laterID = try handle(next)
        #expect(id != laterID)
        let values = try publicText(state.lights())
        #expect(!values.contains("private-") && values.contains("5500"))
        let camera = try publicText(state.cameraSettings())
        #expect(camera.contains("Auto") && camera.contains("800"))
        let args: AIJSON = ["lights": [["handle": id, "brightness": 30]]]
        #expect(throws: MCPAdjustmentError.invalid) { try next.adjustments(args, director: d) }
        let plan = try state.adjustments(args, director: d)
        #expect(plan.summary.contains("60%") && plan.summary.contains("30%") && lamp.writes == 0)
        let result = await plan.apply(director: d) { true }
        #expect(result["status"] as? String == "applied")
        #expect(lamp.writes == 1 && lamp.current.brightness == 30 && d.camera.value(.iso) == "Auto")
        let reply = try publicText(result)
        #expect(!reply.contains("private-") && reply.contains(id))
        #expect(!state.isCurrent(d) && d.lighting.canRestore)
        let repeated = await plan.apply(director: d) { true }
        #expect(repeated["status"] as? String == "stale_snapshot" && lamp.writes == 1)
    }
}

@Test @MainActor func mcpRejectsInvalidMixedPlansAndOptOutsBeforeAnyWrite() async throws {
    try await withMCPDemo { d, lamp in
        let state = MCPReadings(d)
        let id = try handle(state)
        let iso = ["setting": "iso", "value": "800"]
        let bad: [AIJSON] = [
            ["camera": [iso, iso]], ["camera": [["setting": "iso", "value": "0800"]]],
            ["camera": [["setting": "grade", "value": "Film"]]],
            ["camera": [iso], "lights": [["handle": id, "brightness": true]]],
            ["camera": [iso], "lights": [["handle": id, "kelvin": 4310]]],
            ["camera": [iso], "lights": [["handle": id, "power": true]]]
        ]
        for args in bad {
            #expect(throws: MCPAdjustmentError.invalid) { try state.adjustments(args, director: d) }
        }
        let plan = try state.adjustments(["camera": [iso]], director: d)
        let revoked = await plan.apply(director: d) { false }
        #expect(revoked["status"] as? String == "permission_denied")
        d.lighting.setCameraAI(false, sourceID: d.camera.source.id)
        d.lighting.allowAI(false, for: lamp.endpoints[0].id)
        let denied = MCPReadings(d)
        let args: AIJSON = ["lights": [["handle": try handle(denied), "brightness": 20]]]
        #expect(throws: MCPAdjustmentError.denied) { try denied.adjustments(args, director: d) }
        #expect(throws: MCPAdjustmentError.denied) { try denied.adjustments(["camera": [iso]], director: d) }
        #expect(!state.isCurrent(d) && lamp.writes == 0 && d.camera.value(.iso) == "Auto")
    }
}

@Test @MainActor func mcpSceneUsesOnlyApprovedFieldsAndLeavesLookUntouched() async throws {
    try await withMCPDemo { d, lamp in
        d.lighting.bind("key", to: lamp.endpoints[0].id)
        var scene = d.currentRecipe(name: "private-project")
        scene.grade = .film
        scene.camera = ["iso": "800", "compensation": "+0.33 EV"]
        scene.lights = [.init(role: "key", change: .init(colour: .white(4500))),
                        .init(role: "fill", change: .init(brightness: 18), required: false)]
        let state = MCPReadings(d)
        let comparison = try publicText(state.compare(scene, director: d))
        #expect(comparison.contains("missing_fill") && comparison.contains("800") && !comparison.contains("private-"))
        let plan = try state.scene(scene, director: d)
        #expect(lamp.writes == 0 && d.camera.value(.iso) == "Auto")
        let reply = await plan.apply(director: d) { true }
        #expect(reply["status"] as? String == "applied")
        #expect(d.camera.value(.iso) == "800" && d.camera.row("compensation")?.value == "+0.33 EV")
        #expect(d.frames.grade == .off && lamp.writes == 1 && lamp.current.colour == .white(4500))
        let restore = try d.reviewRecovery()
        #expect(!restore.includesGrade && restore.problems.isEmpty && restore.recipe.camera["iso"] == "Auto")
        scene.cameraProfile = CameraSource.sony.id
        #expect(throws: MCPAdjustmentError.blocked) { try MCPReadings(d).scene(scene, director: d) }
    }
}

@Test @MainActor func mcpRechecksRecordingLocksAndPermissionsAfterWaits() async throws {
    try await withMCPDemo { d, lamp in
        let state = MCPReadings(d)
        let plan = try state.adjustments(["lights": [["handle": try handle(state), "brightness": 35]]], director: d)
        d.obs.recordingUnknown = true
        let blocked = await plan.apply(director: d) { true }
        #expect(blocked["status"] as? String == "busy" && lamp.writes == 0)
        d.obs.recordingUnknown = false
        #expect(!state.isCurrent(d))
        let fresh = MCPReadings(d)
        let again = try fresh.adjustments(["lights": [["handle": try handle(fresh), "brightness": 35]]], director: d)
        var allowed = true
        lamp.beforeWrite = { allowed = false }
        let result = await again.apply(director: d) { allowed }
        #expect(result["status"] as? String == "failed" && lamp.writes == 0)
        let text = try publicText(result)
        #expect(!text.contains("private-"))
    }
}

@Test @MainActor func mcpStopsAfterAnUncertainLightAndKeepsConfirmedCameraReadback() async throws {
    try await withMCPDemo { d, lamp in
        let other = MCPTestLamp()
        d.lighting.register(other)
        lamp.failure = .unknown
        let state = MCPReadings(d)
        let rows = try #require(state.lights()["lights"] as? [AIJSON])
        let targets = try rows.map { row -> AIJSON in
            ["handle": try #require(row["handle"] as? String), "brightness": 45]
        }
        let plan = try state.adjustments(["camera": [["setting": "iso", "value": "800"]], "lights": targets], director: d)
        let answer = await plan.apply(director: d) { true }
        #expect(answer["status"] as? String == "outcome_unknown")
        for key in ["confirmed", "uncertain", "skipped"] {
            #expect((answer[key] as? [AIJSON])?.count == 1)
        }
        #expect(d.camera.value(.iso) == "800" && lamp.writes == 1 && other.writes == 0)
        #expect(d.sceneRecovery?.confirmedCamera["iso"] == "800")
    }
}

@Test @MainActor func mcpRechecksPermissionAtQueuedCameraDispatch() async throws {
    try await withMCPDemo { d, _ in
        let state = MCPReadings(d)
        let plan = try state.adjustments(["camera": [["setting": "iso", "value": "800"]]], director: d)
        var allowed = true
        let observation = d.camera.tether.$applying.filter { $0 }.sink { _ in allowed = false }
        defer { observation.cancel() }
        let answer = await plan.apply(director: d) { allowed }
        #expect(answer["status"] as? String != "applied" && !allowed)
        #expect(d.camera.value(.iso) == "Auto" && d.sceneRecovery == nil)
    }
}
