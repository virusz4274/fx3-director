import Foundation
import StudioCore
import Testing
@testable import FX3Director

private func scratchDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    return directory
}

@Test @MainActor func migrateSetsWithoutOverwritingOriginalsOrReplacingCustomNames() throws {
    let directory = try scratchDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("sets.json")
    var custom = Recipe.night[0]
    custom.about = "Different recipe with a built-in name"
    custom.brightness = 37
    let raw = try JSONEncoder().encode([Slot.day1.rawValue: custom])
    try raw.write(to: url)
    let sets = Sets(directory: directory)
    #expect(sets.problem == nil)
    #expect(Recipe.all.count == 26 && Slot.allCases.count == 8)
    #expect(sets[.day1].about == custom.about)
    #expect(sets[.day1].picture == custom.picture)
    #expect(sets[.day1].sceneLights.first?.role == "key")
    #expect(sets[.day1].sceneLights.first?.change.brightness == 37)
    #expect(sets[.day1].sceneLights.first?.required == false)
    for slot in Slot.allCases { #expect(!sets[slot].name.isEmpty) }
    custom.pictureID = UUID()
    custom.lights = [
        .init(role: "fill", change: .init(brightness: 20)),
        .init(role: "background", change: .init(colour: .rgb(0, 50, 100)), required: false)
    ]
    sets[.night3] = custom
    let reopened = Sets(directory: directory)
    #expect(reopened[.night3] == custom.portable)
    #expect(reopened[.day1].picture != reopened[.night3].picture)
    #expect(try Data(contentsOf: url) == raw)
}

@Test @MainActor func unsupportedOrCorruptArchivesRemainUntouched() throws {
    let directory = try scratchDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("sets.v2.json")
    for raw in [Data(#"{"version":30,"recipes":{}}"#.utf8), Data("invalid".utf8)] {
        try raw.write(to: url)
        let sets = Sets(directory: directory)
        sets[.day1] = Recipe.night[0]
        #expect(sets.problem != nil)
        #expect(try Data(contentsOf: url) == raw)
    }
}

@Test func legacyRigHintsAreUniqueAndMissingPinnedInputsNeverFallBack() throws {
    let rig = try JSONDecoder().decode(Rig.self, from: Data(#"{"captureCard":"USB","microphone":"Mic"}"#.utf8))
    let cards = [(id: "a", name: "USB Card"), (id: "b", name: "USB Card")]
    func match(_ key: String?) -> String? {
        Rig.select(cards, pinned: key, id: \.id) { rig.fitsCard($0.name) }?.id
    }
    #expect(match(nil) == nil)
    #expect(match("b") == "b")
    #expect(match("missing") == nil)
    #expect(rig.fitsMicrophone("USB Mic"))
    #expect(throws: CameraError.self) { try JSONDecoder().decode(Rig.self, from: Data(#"{"version":4}"#.utf8)) }
}

@Test func logSurvivesMissingReviewAndKeepsOneEntryWhenReviewArrives() throws {
    let directory = try scratchDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let journal = TakeJournal(directory: directory)
    let data = Data(#"{"title":"Shot","line":"","framing":"","light":"","seconds":3,"takes":2}"#.utf8)
    let original = try JSONDecoder().decode(Shot.self, from: data)
    let reloaded = try JSONDecoder().decode(Shot.self, from: JSONEncoder().encode(original))
    #expect(reloaded.id == original.id && reloaded.takes == 2)
    let session = UUID(), start = Date()
    func route(_ since: Date?) -> RecordingRoute {
        .init(destination: .card, camera: session, recorder: session, format: "", since: since)
    }
    var take = TakeCoordinator(route: route(nil), owner: .timed, shotID: original.id, title: original.title)
    _ = try take.arm(current: route(nil), cancelled: false)
    try journal.write(take.record)
    try take.confirm(route(start), at: start, offset: nil)
    try journal.write(take.record)
    _ = try take.requestStop(route(start), at: start.addingTimeInterval(5))
    try take.confirmStop(route(nil), at: start.addingTimeInterval(5))
    try journal.write(take.record)
    func read() throws -> TakeRecord {
        let files = try FileManager.default.contentsOfDirectory(at: journal.directory, includingPropertiesForKeys: nil)
        #expect(files.count == 1)
        return try JSONDecoder().decode(TakeRecord.self, from: Data(contentsOf: #require(files.first)))
    }
    let result = try read()
    #expect(result.outcome == .stopped && result.outputPath == nil && result.review == nil)
    var reviewed = result
    reviewed.review = "Sample"
    try journal.write(reviewed)
    #expect(try read() == reviewed)
}

@Test @MainActor func invalidOrStaleSuggestionsLeaveCameraAndGradeAlone() async throws {
    let frames = FrameStore()
    let camera = Camera(frames: frames, simulatedOnly: true)
    let director = Director(camera: camera, frames: frames)
    director.speak = false
    camera.startDemo()
    for _ in 0..<100 where frames.live == nil { try await Task.sleep(for: .milliseconds(20)) }
    try #require(frames.live != nil)
    let before = director.proposalBaseline
    let iso = Look.Change(setting: .iso, value: "800", why: "Test")
    let invalid = Look.Change(setting: .iris, value: "f/99", why: "Test")
    for changes in [[iso, iso], [iso, invalid]] {
        await #expect(throws: AIError.invalidAnswer) {
            try await director.apply(changes, [], Grade.night.rawValue, baseline: before)
        }
        #expect(camera.value(.iso) == "400" && frames.grade == .off && !camera.recording)
    }
    var recipe = Recipe.day[0]
    recipe.camera = ["iso": "800"]
    recipe.lights = [.init(role: "missing", change: .init(brightness: 35))]
    await #expect(throws: LightingError.self) { try await director.apply(recipe) }
    #expect(camera.value(.iso) == "400" && frames.grade == .off)
    try await camera.setExact(.iso, to: "640")
    await #expect(throws: CameraError.self) { try await director.apply([iso], [], Grade.night.rawValue, baseline: before) }
    #expect(camera.value(.iso) == "640" && frames.grade == .off)
    recipe.lights = []
    director.obs.format = .vertical
    try await director.apply(recipe)
    #expect(director.obs.format == .vertical && camera.value(.iso) == "800")
    director.runShot(directed: false)
    await Task.yield()
    director.stopEverything()
    await director.task?.value
    #expect(director.countdown == nil && !camera.recording && director.busy == nil)
    await camera.finish()
}

private actor InvalidProposal: AIProvider {
    nonisolated let id = "simulated", label = "Simulated"
    var calls = 0
    func discover() async throws -> AIModelCatalog {
        try .init(provider: id, scope: "test", models: [
            AIModel(id: "fake", invocation: "fake", label: "Fake", isDefault: true, imageLimit: 3)
        ])
    }
    func answer(_ query: AIQuery) async throws -> AIReply {
        calls += 1
        let invalid = #"{"note":"Ready","ready":true,"grade":"No look","changes":[{"setting":"iso","value":"401","why":"Test"}],"lights":[],"physical":[]}"#
        return .init(answer: Data(invalid.utf8), model: "fake", tokens: nil)
    }
}

@Test @MainActor func limitedSharingStopsDirectionBeforeMakingChanges() async throws {
    let fake = InvalidProposal(), suite = UUID().uuidString
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let advisor = StudioAdvisor(registry: .init(providers: [fake]), defaults: preferences)
    await advisor.connect(to: fake.id)
    await advisor.setSharing(.text)
    let frames = FrameStore(), camera = Camera(frames: frames, simulatedOnly: true)
    let director = Director(camera: camera, frames: frames, advisor: advisor, defaults: preferences)
    director.speak = false
    camera.startDemo()
    director.setLook("A warm key light")
    director.directMe()
    director.runShot()
    let problems = director.notes.filter { $0.kind == .problem }
    #expect(problems.count == 3 && problems.allSatisfy { $0.text.contains("Enable direction") })
    #expect(director.busy == nil && director.countdown == nil && !camera.recording)
    #expect(await fake.calls == 0)
    await camera.finish()
}

@Test @MainActor func readyCannotOverrideARejectedAdjustment() async throws {
    let fake = InvalidProposal(), suite = UUID().uuidString
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let advisor = StudioAdvisor(registry: .init(providers: [fake]), defaults: preferences)
    await advisor.connect(to: fake.id)
    let frames = FrameStore(), camera = Camera(frames: frames, simulatedOnly: true)
    let director = Director(camera: camera, frames: frames, advisor: advisor)
    director.speak = false
    camera.startDemo()
    for _ in 0..<100 where frames.live == nil { try await Task.sleep(for: .milliseconds(20)) }
    try #require(frames.live != nil)
    director.runShot()
    await director.task?.value
    #expect(await fake.calls == 1)
    #expect(director.notes.last?.kind == .problem)
    #expect(!camera.recording && camera.value(.iso) == "400")
    #expect(director.runningTake == nil && director.countdown == nil)
    await camera.finish()
}
