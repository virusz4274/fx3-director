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
    #expect(!obs.commandInFlight && obs.commandKind == nil)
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

@Test @MainActor func streamConfirmationRejectsExternalChangesInBothDirections() async throws {
    for wasLive in [false, true] {
        var commands: [String] = []
        let obs = OBS { method, _ in
            commands.append(method)
            return ["outputActive": method == "GetStreamStatus" && !wasLive]
        }
        obs.state = .ready
        obs.format = .live
        obs.streaming = wasLive
        let choice = try #require(obs.streamConfirmation)
        #expect(choice.ending == wasLive)
        await #expect(throws: CameraError.self) { try await obs.confirmStream(choice) }
        #expect(commands == ["GetRecordStatus", "GetStreamStatus"])
        #expect(obs.streaming != wasLive && !obs.commandInFlight)
    }
}

@Test @MainActor func streamConfirmationExpiresOnReconnectUncertaintyOrRestart() async throws {
    var commands: [String] = []
    let makeOBS = { @MainActor in
        let obs = OBS { method, _ in
            commands.append(method)
            return ["outputActive": method == "GetStreamStatus", "outputDuration": 5000]
        }
        obs.state = .ready
        obs.streaming = true
        return obs
    }
    let obs = makeOBS(), other = makeOBS()
    let choice = try #require(obs.streamConfirmation)
    await #expect(throws: CameraError.self) { try await other.confirmStream(choice) }
    obs.recordingUnknown = true
    #expect(obs.streamConfirmation == nil)
    obs.recordingUnknown = false
    await #expect(throws: CameraError.self) { try await obs.confirmStream(choice) }
    let resumed = try #require(obs.streamConfirmation)
    obs.streaming = false
    obs.streaming = true
    await #expect(throws: CameraError.self) { try await obs.confirmStream(resumed) }
    let beforeFormat = try #require(obs.streamConfirmation)
    obs.format = .live
    obs.format = .rant
    await #expect(throws: CameraError.self) { try await obs.confirmStream(beforeFormat) }
    let beforeRecording = try #require(obs.streamConfirmation)
    obs.recording = true
    obs.recording = false
    await #expect(throws: CameraError.self) { try await obs.confirmStream(beforeRecording) }
    #expect(commands.isEmpty)

    // A stream restarted between polls can still report active at both ends.
    obs.streamMilliseconds = 90_000
    let beforeReset = try #require(obs.streamConfirmation)
    await #expect(throws: CameraError.self) { try await obs.confirmStream(beforeReset) }
    #expect(commands == ["GetRecordStatus", "GetStreamStatus"])
}

@Test @MainActor func endStreamConfirmationSurvivesPollingAndStopsOnlyTheStreamOnce() async throws {
    var commands: [String] = []
    var live = true
    let obs = OBS { method, _ in
        commands.append(method)
        switch method {
        case "GetRecordStatus": return ["outputActive": true]
        case "GetStreamStatus": return ["outputActive": live]
        case "StopStream": live = false; return [:]
        default: throw CameraError("Unexpected OBS request")
        }
    }
    obs.state = .ready
    try await obs.refresh()
    let choice = try #require(obs.streamConfirmation)
    try await obs.refresh()
    try await obs.confirmStream(choice)
    #expect(!obs.streaming && obs.recording && !obs.recordingUnknown)
    await #expect(throws: CameraError.self) { try await obs.confirmStream(choice) }
    #expect(commands.filter { $0.hasPrefix("Stop") || $0.hasPrefix("Start") } == ["StopStream"])
}

@Test @MainActor func disconnectReportsOnlyConfirmedOBSActivity() throws {
    let obs = OBS()
    #expect(obs.disconnectWarning == nil)
    obs.commandInFlight = true
    let pending = try #require(obs.disconnectWarning)
    #expect(pending.contains("before confirming") && !pending.contains("last reported"))
    obs.commandInFlight = false
    obs.streaming = true
    let live = try #require(obs.disconnectWarning)
    #expect(live.contains("live stream") && !live.contains("recording"))
    obs.recording = true
    let both = try #require(obs.disconnectWarning)
    #expect(both.contains("recording") && both.contains("live stream"))
    obs.streaming = false
    let recording = try #require(obs.disconnectWarning)
    #expect(recording.contains("recording") && !recording.contains("stream"))
}
