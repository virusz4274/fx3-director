import AppKit
import StudioCore
import Testing
@testable import FX3Director

private func personalSet() -> Recipe {
    Recipe(name: "Desk", about: "", room: "", camera: ["iso": "400"], grade: .film, lights: [
        .init(role: "key", change: .init(brightness: 40, colour: .white(4400))),
        .init(role: "fill", change: .init(brightness: 12))
    ])
}

@MainActor @Test func quickSetOmissionsWaitForConfirmationAcrossRestarts() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let sets = Sets(directory: dir, pictureDirectory: dir)
    let original = personalSet()
    sets.request(.day1, recipe: original)
    #expect(sets.pending == nil && sets[.day1] == original)
    var incomplete = original
    incomplete.camera = [:]
    incomplete.lights = [.init(role: "key", change: .init(brightness: 30))]
    sets.request(.day1, recipe: incomplete)
    let change = try #require(sets.pending)
    #expect(change.warnings.contains { $0.contains("ISO") })
    #expect(change.warnings.contains { $0.contains("Key") })
    #expect(change.warnings.contains { $0.contains("Fill") })
    #expect(Sets(directory: dir)[.day1] == original)
    sets.pending = nil
    sets.request(.day1, recipe: Recipe.day[2])
    #expect(sets.pending != nil && sets[.day1] == original)
    sets.pending = nil
    sets.request(.day1, recipe: incomplete)
    sets.confirm(try #require(sets.pending))
    #expect(Sets(directory: dir)[.day1] == incomplete)
    sets.confirm(change)
    #expect(sets.problem != nil && sets[.day1] == incomplete)
}

@MainActor @Test func quickSetPhotoAndArchiveFailuresLeavePreviousPairIntact() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let pictures = dir.appendingPathComponent("Pictures")
    let sets = Sets(directory: dir, pictureDirectory: pictures)
    let context = try #require(CGContext(data: nil, width: 16, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
                                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    let image = try #require(context.makeImage())
    sets.request(.night1, recipe: personalSet(), image: image)
    let original = sets[.night1]
    let url = pictures.appendingPathComponent(original.picture.lastPathComponent)
    let data = try Data(contentsOf: url)
    #expect(original.pictureID != nil && NSImage(data: data) != nil)
    var replacement = personalSet()
    replacement.name = "New setup"
    sets.request(.night1, recipe: replacement)
    #expect(sets.pending?.warnings.contains { $0.contains("picture") } == true)
    sets.pending = nil

    let blocked = Sets(directory: dir, pictureDirectory: url)
    blocked.request(.night1, recipe: replacement, image: image)
    #expect(blocked.problem != nil && blocked[.night1] == original)
    #expect(Sets(directory: dir)[.night1] == original)
    replacement.adjust = Adjust(contrast: .nan)
    sets.request(.night1, recipe: replacement, image: image)
    #expect(sets.problem != nil && sets[.night1] == original)
    #expect(Sets(directory: dir)[.night1] == original)
    #expect(try Data(contentsOf: url) == data)
    #expect(try FileManager.default.contentsOfDirectory(atPath: pictures.path) == [url.lastPathComponent])
}

@MainActor @Test(arguments: [true, false])
func unknownQuickSetSlotsBlockFactoryFallbackAndPreserveArchives(legacy: Bool) throws {
    struct Archive: Encodable {
        let version = 2
        let recipes: [String: Recipe]
    }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let old = directory.appendingPathComponent("sets.json")
    let current = directory.appendingPathComponent("sets.v2.json")
    let malformed = ["Day 1 ": personalSet(), Slot.night1.rawValue: personalSet()]
    // A malformed current archive must also take precedence over a valid older copy.
    let oldData = try JSONEncoder().encode(legacy ? malformed : [Slot.day1.rawValue: personalSet()])
    let currentData = try JSONEncoder().encode(Archive(recipes: malformed))
    try oldData.write(to: old)
    if !legacy { try currentData.write(to: current) }

    let sets = Sets(directory: directory, pictureDirectory: directory)
    #expect(!sets.available && sets.problem != nil && sets.recipes.isEmpty)
    #expect(throws: CameraError.self) { try sets.recipe(for: .day1) }
    sets.request(.day1, recipe: Recipe.day[1])
    #expect(sets.pending == nil)
    #expect(try Data(contentsOf: old) == oldData)
    if legacy {
        #expect(!FileManager.default.fileExists(atPath: current.path))
    } else {
        #expect(try Data(contentsOf: current) == currentData)
    }
}

@MainActor @Test func staleQuickSetConfirmationKeepsNewerSlotsAndFirstSave() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let sets = Sets(directory: directory, pictureDirectory: directory)
    let initiallyEmpty = Sets(directory: directory, pictureDirectory: directory)
    sets.request(.night1, recipe: personalSet())
    initiallyEmpty.request(.day1, recipe: personalSet())
    #expect(!initiallyEmpty.available && initiallyEmpty.problem != nil)
    let stale = Sets(directory: directory, pictureDirectory: directory)
    stale.request(.night1, recipe: Recipe.night[1])
    let pending = try #require(stale.pending)
    sets.request(.night3, recipe: personalSet())
    stale.confirm(pending)
    #expect(!stale.available && stale.problem != nil)
    let latest = Sets(directory: directory, pictureDirectory: directory)
    #expect(latest.recipes == sets.recipes && latest.recipes.count == 2)
}

@MainActor @Test func sceneAndQuickSetCaptureIdentifyUnassignedAndDisconnectedLights() async throws {
    let frames = FrameStore()
    let d = Director(camera: Camera(frames: frames, simulatedOnly: true), frames: frames)
    defer { d.lighting.shutdown() }
    await d.lighting.prepareDemoLights()
    let key = try #require(d.lighting.endpoints.first)
    d.lighting.bind("key", to: key.id)
    let draft = try d.captureScene()
    #expect(draft.warnings.contains { $0.contains("Backlight") && $0.contains("Assign roles") })
    d.save(to: .day1)
    let change = try #require(d.sets.pending)
    #expect(change.warnings == draft.warnings && d.sets.recipes.isEmpty)
    d.sets.confirm(change)
    #expect(d.sets[.day1].sceneLights.map(\.role) == ["key"])
    let saved = d.sets[.day1]
    let scene = try d.sceneLibrary.save(recipe: saved, includesGrade: true)
    d.lighting.ledlyd.disconnectAll()
    let update = try d.captureScene(replacing: scene)
    #expect(update.removals.contains { $0.contains("Key") })
    #expect(update.warnings.contains { $0.contains("Connect the light") })
    d.save(to: .day1)
    #expect(d.sets.problem != nil && d.sets[.day1] == saved)
}
