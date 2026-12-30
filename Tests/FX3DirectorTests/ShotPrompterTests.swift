import Foundation
import StudioCore
import Testing
@testable import FX3Director

@MainActor struct ShotPrompterTests {
    private func makeDirector() throws -> Director {
        let frames = FrameStore()
        let camera = Camera(frames: frames, simulatedOnly: true)
        camera.wantsLiveView = false
        let director = Director(camera: camera, frames: frames)
        let shots = try JSONDecoder().decode([Shot].self, from: Data("""
            [{"title":"Opening","line":"Welcome back","framing":"","light":"","seconds":5},
             {"title":"Cutaway","line":"  ","framing":"","light":"","seconds":3}]
            """.utf8))
        director.script = Script(title: "Demo", look: "", shots: shots)
        return director
    }

    @Test func automaticLinesYieldOnlyToAStartedReader() throws {
        let d = try makeDirector()
        let ui = UIState(offline: true)
        let reader = PrompterSession(director: d, directory: nil)
        func preview() -> Shot? { ui.previewShot(d, reader: reader, hasHDMI: true) }
        #expect(ui.previewShot(d, reader: reader, hasHDMI: false) == nil)
        #expect(preview()?.line == "Welcome back" && reader.draft.isEmpty)
        ui.showingPrompter = true
        reader.choose(.window)
        reader.draft = "A separate rehearsal"
        #expect(preview()?.line == "Welcome back")
        reader.start()
        #expect(reader.frame?.paused == true && preview() == nil)
        reader.end()
        #expect(preview()?.line == "Welcome back" && reader.draft == "A separate rehearsal")
        ui.prompter = false
        #expect(preview() == nil)
        ui.prompter = true
        d.shotIndex = 1
        #expect(preview() == nil)
    }

    @Test func cameraLinesStayStillUntilRecordingAndResetOnStop() async throws {
        let d = try makeDirector()
        let ui = UIState(offline: true)
        let reader = PrompterSession(director: d, directory: nil)
        d.camera.startDemo()
        d.countdown = 2
        #expect(ui.previewShot(d, reader: reader, hasHDMI: false)?.line == "Welcome back")
        #expect(d.shotScrollStart == nil)
        d.countdown = nil
        try await d.camera.startRecording()
        #expect(d.shotScrollStart != nil && d.shotScrollStart == d.camera.recordingSince)
        try await d.camera.stopRecording()
        #expect(d.shotScrollStart == nil)
        await d.camera.finish()
    }

    @Test func obsTimedSectionDoesNotResumeTheOldFileClock() throws {
        let d = try makeDirector()
        d.obs.state = .ready
        func route() -> RecordingRoute {
            .init(destination: .obs, camera: d.camera.sessionID, recorder: d.obs.sessionID,
                  format: d.obs.format.rawValue, since: d.obs.recordingSince)
        }
        let start = Date(timeIntervalSince1970: 100)
        var manual = TakeCoordinator(route: route(), owner: .manual, shotID: d.shot?.id, title: "Opening")
        _ = try manual.arm(current: route(), cancelled: false)
        d.obs.recording = true
        #expect(d.shotScrollStart == nil)
        try manual.confirm(route(), at: start, offset: 0)
        d.manualTake = manual
        #expect(d.shotScrollStart == start)
        d.obs.recordingUnknown = true
        #expect(d.shotScrollStart == nil)
        d.obs.recordingUnknown = false
        d.countdown = 3
        #expect(d.shotScrollStart == nil)
        d.countdown = nil
        var section = TakeCoordinator(route: route(), owner: .timed, shotID: d.shot?.id, title: "Section")
        _ = try section.arm(current: route(), cancelled: false)
        try section.confirm(route(), at: start.addingTimeInterval(30), offset: 30)
        d.runningTake = section
        d.takeSince = section.record.started
        #expect(d.shotScrollStart == start.addingTimeInterval(30))
        d.takeSince = nil
        d.runningTake = nil
        _ = try section.requestStop(route(), at: start.addingTimeInterval(37))
        d.countCompletedTake(section)
        #expect(d.obs.recording && d.shotScrollStart == nil)
    }
}
