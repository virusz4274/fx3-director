import Foundation
import Testing
@testable import FX3Director

@Test @MainActor func lostStopReplyRequiresEvidenceAndNeverRepeatsTheTrigger() async throws {
    var commands: [String] = []
    var rolling = true
    let obs = OBS { method, _ in
        commands.append(method)
        switch method {
        case "GetRecordStatus": return ["outputActive": rolling, "outputDuration": 5000]
        case "GetStreamStatus": return ["outputActive": false]
        case "StopRecord": throw OBS.Refused(code: 207, text: "busy")
        default: throw CameraError("Unexpected OBS request")
        }
    }
    obs.state = .ready
    try await obs.refresh()
    await #expect(throws: OBS.Refused.self) { try await obs.stopRecording() }
    #expect(obs.recordingUnknown && obs.recording)
    #expect(commands.filter { $0 == "StopRecord" }.count == 1)
    rolling = false
    try await obs.refresh()
    #expect(!obs.recording && !obs.recordingUnknown)
    #expect(commands.allSatisfy { ["GetRecordStatus", "GetStreamStatus", "StopRecord"].contains($0) })
}

@Test @MainActor func externalOBSRestartRevokesStopOwnership() async throws {
    var commands: [String] = []
    let obs = OBS { method, _ in
        commands.append(method)
        return ["outputActive": method == "GetRecordStatus", "outputDuration": 1000]
    }
    obs.recording = true
    obs.seconds = 100
    await #expect(throws: CameraError.self) { try await obs.stopRecording() }
    #expect(!commands.contains("StopRecord"))
    #expect(obs.recording)
}
