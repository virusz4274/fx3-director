import Foundation
import StudioCore
import Testing
@testable import FX3Director

/// Avoid standard preferences, production archives, discovery and live connections.
@MainActor private struct RestartFixture {
    let suite = "RestartTests.\(UUID())"
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var defaults: UserDefaults { UserDefaults(suiteName: suite)! }
    var file: URL { directory.appendingPathComponent("script.json") }

    func director(offline: Bool = false) -> Director {
        let frames = FrameStore()
        let camera = Camera(frames: frames, simulatedOnly: offline)
        camera.wantsLiveView = false
        return Director(camera: camera, frames: frames, defaults: defaults, directory: directory)
    }

    func clean() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
}

@Test @MainActor func restartRestoresScriptProgressFormatAndPreferencesWithoutConnecting() async throws {
    let f = RestartFixture()
    defer { f.clean() }
    let legacy = Data(#"{"title":"Fixture","look":"","shots":[{"title":"A","line":"","framing":"","light":"","seconds":5},{"title":"B","line":"","framing":"","light":"","seconds":6}]}"#.utf8)
    try FileManager.default.createDirectory(at: f.directory, withIntermediateDirectories: true)
    try legacy.write(to: f.file)
    let a = f.director()
    #expect(try Data(contentsOf: f.file) == legacy)
    #expect(a.shot?.title == "A" && a.scriptProblem == nil)
    a.shotIndex = 1
    a.script?.shots[1].takes = 3
    a.script?.shots[1].good = true
    a.speak = false
    f.defaults.set(true, forKey: "watchLight")
    a.cleaner.auto = false
    a.brief = "Unsent draft"
    a.choose(.vertical)
    await a.task?.value
    let archive = try Data(contentsOf: f.file)
    let b = f.director()
    #expect(b.shotIndex == 1 && b.shot?.title == "B" && b.shot == a.shot)
    #expect(b.shot?.takes == 3 && b.shot?.good == true && b.brief.isEmpty)
    #expect(!b.speak && !b.advisor.allowsBackground && !b.cleaner.auto)
    #expect(b.obs.format == .vertical && b.obs.state == .off)
    #expect(!b.listening && !b.isRecording && !b.preferOBS && !b.camera.isReady)
    #expect(try Data(contentsOf: f.file) == archive)
    b.shotIndex = 0
    #expect(f.director().shot?.title == "A")
}

@Test @MainActor func restartProtectsUnreadableScriptAndAdvisorPreferences() throws {
    let f = RestartFixture()
    defer { f.clean() }
    let bad = Data("unreadable".utf8)
    try FileManager.default.createDirectory(at: f.directory, withIntermediateDirectories: true)
    try bad.write(to: f.file)
    f.defaults.set(bad, forKey: "advisor.preferences.v1")
    let d = f.director()
    #expect(d.script == nil && d.scriptUnreadable && d.scriptProblem != nil)
    d.script = Script(title: "Replacement", look: "", shots: [])
    d.save()
    #expect(try Data(contentsOf: f.file) == bad)
    #expect(d.advisor.preferencesProblem != nil && d.advisor.providerID.isEmpty)
    d.advisor.select(provider: "")
    #expect(f.defaults.data(forKey: "advisor.preferences.v1") == bad)
}

@Test @MainActor func olderWindowCannotOverwriteNewerScriptProgressOrRecreateDeletedFile() throws {
    let f = RestartFixture()
    defer { f.clean() }
    let script = try JSONDecoder().decode(Script.self, from: Data(#"{"title":"Test","look":"","shots":[{"title":"A","line":"","framing":"","light":"","seconds":5}]}"#.utf8))
    let first = f.director()
    first.script = script
    let stale = f.director()
    first.script?.shots[0].takes = 2
    let current = try Data(contentsOf: f.file)
    stale.script?.shots[0].good = true
    #expect(stale.scriptProblem?.contains("changed") == true)
    #expect(try Data(contentsOf: f.file) == current)
    #expect(f.director().shot?.takes == 2)
    try FileManager.default.removeItem(at: f.file)
    first.save()
    #expect(first.scriptProblem != nil && !FileManager.default.fileExists(atPath: f.file.path))
}

@Test @MainActor func restartRemembersChosenQuickSetGroupAndIgnoresDemoChanges() async throws {
    let f = RestartFixture()
    defer { f.clean() }
    let d = f.director()
    #expect(f.defaults.object(forKey: "studio.quickSets.day") == nil)
    let chosen = !d.sets.day
    d.sets.day = chosen
    let next = f.director()
    #expect(next.sets.day == chosen)
    next.camera.startDemo()
    next.sets.day = !chosen
    let monitor = HDMI(camera: f.director(offline: true).camera)
    next.select(.sony, hdmi: monitor, connect: false)
    await next.task?.value
    #expect(next.sets.day == chosen && f.director().sets.day == chosen)
}

@Test @MainActor func unreadableQuickSetsNeverRecallFactoryLooksByClickVoiceOrCoaching() async throws {
    let f = RestartFixture()
    defer { f.clean() }
    try FileManager.default.createDirectory(at: f.directory, withIntermediateDirectories: true)
    for filename in ["sets.json", "sets.v2.json"] {
        let file = f.directory.appendingPathComponent(filename)
        let damaged = Data("invalid".utf8)
        try damaged.write(to: file)
        let d = f.director()
        d.speak = false
        #expect(!d.sets.available && d.sets.problem != nil)
        #expect(throws: CameraError.self) { try d.sets.recipe(for: .day1) }
        d.use(.day1)
        await d.task?.value
        #expect(d.activityNote?.kind == .problem && d.frames.grade == .off)
        d.coach(.night1)
        await d.task?.value
        #expect(d.activityNote?.kind == .problem && d.frames.grade == .off)
        d.heard("Director, use set one")
        #expect(d.notes.last?.text == d.sets.problem && d.busy == nil)
        #expect(try Data(contentsOf: file) == damaged)
        try FileManager.default.removeItem(at: file)
    }
}

@Test @MainActor func restartIsolatesDemoChangesAndRestoresColourForTheSameSource() async throws {
    let f = RestartFixture()
    defer { f.clean() }
    let d = f.director()
    d.speak = false
    d.cleaner.auto = false
    try await d.setGrade(.film)
    let adjustment = Adjust(contrast: 7)
    d.keep(adjustment)
    let simulated = f.director(offline: true)
    #expect(!simulated.persists && simulated.frames.grade == .off)
    simulated.cleaner.auto = true
    await simulated.advisor.setExtra(\.background, enabled: true)
    #expect(!simulated.advisor.allowsBackground)
    simulated.speak = true
    simulated.script = Script(title: "Temporary", look: "", shots: [])
    #expect(!FileManager.default.fileExists(atPath: f.file.path))
    let monitor = HDMI(camera: simulated.camera)
    d.camera.startDemo()
    d.speak = true
    d.cleaner.auto = true
    await d.advisor.setExtra(\.background, enabled: true)
    try await d.setGrade(.night)
    d.keep(.none)
    d.select(.sony, hdmi: monitor, connect: false)
    await d.task?.value
    #expect(!d.camera.demo && !d.camera.isReady && d.frames.grade == .film && d.frames.adjust == adjustment)
    #expect(!d.speak && !d.advisor.allowsBackground && !d.cleaner.auto)
    #expect(f.defaults.object(forKey: "watchLight") == nil)
    d.select(.fuji, hdmi: monitor, connect: false)
    await d.task?.value
    #expect(d.frames.grade == .off && d.frames.adjust == .none)
    try await d.setGrade(.amber)
    let reopened = f.director()
    #expect(reopened.frames.grade == .film && reopened.frames.adjust == adjustment)
    reopened.select(.fuji, hdmi: monitor, connect: false)
    await reopened.task?.value
    #expect(reopened.frames.grade == .amber && reopened.frames.adjust == .none)
    #expect(!reopened.camera.isReady && !reopened.isRecording && !reopened.cleaner.auto)
}

@Test @MainActor func lookReviewAndRestoreStayWithTheirDisconnectedCameraSource() async throws {
    let f = RestartFixture()
    defer { f.clean() }
    let monitor = HDMI(camera: f.director(offline: true).camera)
    let d = f.director()
    let correction = Adjust(contrast: 7)
    let phone = CameraSource.blackmagic
    f.defaults.set(Grade.film.rawValue, forKey: "grade" + phone.preferenceSuffix)
    f.defaults.set(try JSONEncoder().encode(correction), forKey: "adjust" + phone.preferenceSuffix)

    d.select(.fuji, hdmi: monitor, connect: false)
    await d.task?.value
    try #require(d.camera.isFuji && !d.camera.isReady && d.frames.grade == .off)
    var recipe = Recipe(name: "Look only", about: "", room: "", camera: [:], grade: .film, adjust: correction)
    _ = try await d.applyScene(d.review(recipe, includesGrade: true))
    let applied = d.currentLook
    let restore = try d.reviewRecovery()
    recipe.grade = .night
    let checked = d.review(recipe, includesGrade: true)
    try #require(checked.problems.isEmpty)

    // Both sources have the same idle tether and identical colour settings.
    d.select(phone, hdmi: monitor, connect: false)
    await d.task?.value
    try #require(d.camera.isPhone && !d.camera.isReady && d.currentLook == applied)
    await #expect(throws: CameraError.self) { try await d.applyScene(checked) }
    #expect(throws: CameraError.self) { try d.reviewRecovery() }
    await #expect(throws: CameraError.self) { try await d.applyScene(restore) }
    #expect(d.currentLook == applied)

    let reopened = f.director()
    reopened.select(phone, hdmi: monitor, connect: false)
    await reopened.task?.value
    #expect(reopened.currentLook == applied)
}

@Test @MainActor func changedEquipmentPinBlocksScenesAndQuickSetsBeforeAnyWrite() async throws {
    let f = RestartFixture()
    defer { f.clean() }
    let d = f.director(), other = f.director()
    await d.camera.select(.fuji, connect: false)
    let model = TetherModel(name: "Fixture", setup: "", make: { DemoTetherCamera() })
    d.camera.tether.connect(model, demo: false, preview: false)
    for _ in 0..<150 where !d.camera.isReady { try await Task.sleep(for: .milliseconds(10)) }
    try #require(d.camera.isReady && d.camera.value(.iso) == "Auto")
    let recipe = Recipe(name: "Camera", about: "", room: "", camera: ["iso": "400"], grade: .film)
    let checked = d.review(recipe, includesGrade: true)
    let lights = [SceneLight(role: "key", change: .init(brightness: 20), required: false)]
    let plan = try d.lighting.plan(lights)
    try #require(checked.problems.isEmpty)
    try other.lighting.changeProfile(.camera(.init(sourceID: CameraSource.sony.id, identity: nil)))
    #expect(d.lighting.activeProfile.id == other.lighting.activeProfile.id)
    #expect(throws: CameraError.self) { try d.captureScene() }
    #expect(!d.review(recipe, includesGrade: true).problems.isEmpty)
    await #expect(throws: CameraError.self) { try await d.applyScene(checked) }
    await #expect(throws: CameraError.self) { try await d.apply(recipe) }

    var optional = recipe
    optional.camera = [:]
    optional.lights = lights
    #expect(!d.review(optional, includesGrade: true).problems.isEmpty)
    await #expect(throws: CameraError.self) {
        try await d.execute([:], plan: plan, grade: .film, adjust: .none)
    }
    #expect(d.camera.value(.iso) == "Auto" && d.frames.grade == .off)
    #expect(f.defaults.object(forKey: "grade.fujifilm") == nil)
    await d.camera.finish()
}

@Test @MainActor func restartKeepsWhiteAndColourPresetsAndProtectsUnreadableEntries() throws {
    let f = RestartFixture()
    defer { f.clean() }
    let a = LEDLYDPresets(defaults: f.defaults)
    let white = try LEDLYDReport([1, 1, 46, 45, 0, 0, 100, 1, 0, 0])
    let colour = try LEDLYDReport([2, 1, 45, 46, 24, 1, 80, 1, 0, 0])
    a.name = "Softbox"
    a.save(white)
    a.name = "Background"
    a.save(colour)
    let b = LEDLYDPresets(defaults: f.defaults)
    #expect(b.values == ["Softbox": white.setting, "Background": colour.setting])
    b.remove("Background")
    #expect(LEDLYDPresets(defaults: f.defaults).values == ["Softbox": white.setting])
    let bad = Data(#"{"White":{"brightness":46,"kelvin":4500},"Broken":"unknown"}"#.utf8)
    f.defaults.set(bad, forKey: "LEDLYD.presets")
    let device = LEDLYDDevice(id: UUID(), name: "Test")
    f.defaults.set([device.id.uuidString: "Key", "broken": 12] as [String: Any], forKey: "LEDLYD.lightNames")
    let c = LEDLYDPresets(defaults: f.defaults)
    #expect(c.presetsProblem != nil && c.namesProblem != nil)
    #expect(c.values == ["White": white.setting] && c.name(for: device) == "Key")
    c.nickname(for: device).wrappedValue = "Changed"
    c.name = "White"
    c.save(colour)
    c.remove("White")
    #expect(f.defaults.data(forKey: "LEDLYD.presets") == bad)
    #expect(f.defaults.dictionary(forKey: "LEDLYD.lightNames")?["broken"] as? Int == 12)
    #expect(c.name(for: device) == "Key" && c.values["White"] == white.setting)
}

@Test @MainActor func invalidStoredColourIsIsolatedUntilExplicitReplacement() async throws {
    let f = RestartFixture()
    defer { f.clean() }
    let outOfRange = Data(#"{"brightness":1e30}"#.utf8)
    f.defaults.set(outOfRange, forKey: "adjust")
    f.defaults.set("Future look", forKey: "grade.fujifilm")
    let d = f.director()
    #expect(d.colourProblem != nil && d.frames.adjust == .none)
    let valid = Adjust(contrast: 18)
    d.keep(valid)
    try await d.setGrade(.film)
    #expect(f.defaults.data(forKey: "adjust") == outOfRange)
    #expect(f.director().frames.grade == .film)
    let monitor = HDMI(camera: f.director(offline: true).camera)
    d.select(.fuji, hdmi: monitor, connect: false)
    await d.task?.value
    #expect(d.colourProblem != nil && d.frames.grade == .off)
    d.keep(valid)
    try await d.setGrade(.amber)
    d.replaceUnreadableColour(for: .sony)
    #expect(f.defaults.string(forKey: "grade.fujifilm") == "Future look")
    d.replaceUnreadableColour(for: .fuji)
    #expect(d.colourProblem == nil && f.defaults.string(forKey: "grade.fujifilm") == Grade.amber.rawValue)
    let next = f.director()
    #expect(next.frames.grade == .film && next.frames.adjust == .none && next.colourProblem != nil)
    next.keep(valid)
    next.replaceUnreadableColour(for: .sony)
    let reopened = f.director()
    #expect(reopened.frames.adjust == valid && reopened.colourProblem == nil)
    reopened.select(.fuji, hdmi: monitor, connect: false)
    await reopened.task?.value
    #expect(reopened.frames.adjust == valid && reopened.frames.grade == .amber && reopened.colourProblem == nil)
}

@Test @MainActor func manualOBSWithTimedSectionsCountsOnlyCompletedSectionsAfterRestart() throws {
    let f = RestartFixture()
    defer { f.clean() }
    let d = f.director()
    let data = Data(#"{"title":"Test","look":"","shots":[{"title":"A","line":"","framing":"","light":"","seconds":3}]}"#.utf8)
    d.script = try JSONDecoder().decode(Script.self, from: data)
    let id = UUID(), start = Date()
    func obs(_ since: Date?) -> RecordingRoute {
        .init(destination: .obs, camera: id, recorder: id, format: "test", since: since)
    }
    var recording = TakeCoordinator(route: obs(nil), owner: .manual, shotID: d.shot?.id, title: "A")
    _ = try recording.arm(current: obs(nil), cancelled: false)
    try recording.confirm(obs(start), at: start, offset: 0)
    d.manualTake = recording
    for cancelled in [true, false, false] {
        var section = TakeCoordinator(route: obs(start), owner: .timed, shotID: d.shot?.id, title: "A")
        _ = try section.arm(current: obs(start), cancelled: false)
        try section.confirm(obs(start), at: start, offset: 2)
        _ = try section.requestStop(obs(start), at: Date(), cancelled: cancelled)
        d.countCompletedTake(section)
    }
    _ = try recording.requestStop(obs(start), at: Date(), explicit: true)
    try recording.confirmStop(obs(nil), at: Date())
    d.countCompletedTake(recording)
    #expect(f.director().shot?.takes == 2)
}

@Test @MainActor func lastValidTakeCountRemainsReadableAfterAnotherSection() throws {
    let f = RestartFixture()
    defer { f.clean() }
    let line = #"{"title":"A","line":"","framing":"","light":"","seconds":5,"takes":\#(Int.max - 1)}"#
    let data = Data(#"{"title":"Test","look":"","shots":[\#(line)]}"#.utf8)
    let d = f.director()
    d.script = try JSONDecoder().decode(Script.self, from: data)
    let start = Date()
    let route = RecordingRoute(destination: .obs, camera: UUID(), recorder: UUID(), format: "test", since: start)
    var take = TakeCoordinator(route: route, owner: .timed, shotID: d.shot?.id, title: "A")
    _ = try take.arm(current: route, cancelled: false)
    try take.confirm(route, at: start, offset: 2)
    _ = try take.requestStop(route, at: Date())
    d.countCompletedTake(take)
    #expect(d.shot?.takes == Int.max - 1)
    #expect(f.director().shot?.takes == Int.max - 1)
}

@Test @MainActor func savedScriptNeedsConfirmationAndInvalidProgressIsPreserved() throws {
    let f = RestartFixture()
    defer { f.clean() }
    let line = #"{"title":"A","line":"","framing":"","light":"","seconds":5,"takes":3}"#
    let data = Data(#"{"title":"Test","look":"","shots":[\#(line)]}"#.utf8)
    let d = f.director()
    d.script = try JSONDecoder().decode(Script.self, from: data)
    let old = d.script
    d.writeScript()
    #expect(d.task == nil && d.shot?.takes == 3)
    d.script?.shots[0].good = true
    d.writeScript(replacing: old)
    #expect(d.task == nil && d.shot?.good == true)
    for invalid in [-1, Int.max] {
        var broken = try #require(d.script)
        broken.shots[0].takes = invalid
        let bytes = try JSONEncoder().encode(broken)
        try bytes.write(to: f.file)
        let next = f.director()
        #expect(next.scriptUnreadable && next.script == nil)
        next.save()
        #expect(try Data(contentsOf: f.file) == bytes)
    }
}
