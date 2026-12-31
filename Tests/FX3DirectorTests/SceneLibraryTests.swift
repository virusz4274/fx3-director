import AppKit
import StudioCore
import Testing
@testable import FX3Director

private func sceneDirectory() throws -> URL {
    let url = TestScratch.parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    return url
}

@Test @MainActor func namedScenesPersistBeyondEightAndLeaveSlotsAlone() throws {
    let directory = try sceneDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let sets = Sets(directory: directory)
    sets[.night2] = Recipe.day[1]
    let slot = try Data(contentsOf: directory.appendingPathComponent("sets.v2.json"))
    let library = SceneLibrary(directory: directory)
    for original in Recipe.all {
        try library.save(recipe: original, includesGrade: true)
    }
    #expect(library.scenes.count == Recipe.all.count)
    let original = try #require(library.scenes.first)
    #expect(original.recipe.sceneLights.first?.role == "key")
    try library.rename(original.id, to: "  My desk  ")
    #expect(library.scenes.first?.recipe.name == "My desk")
    #expect(throws: CameraError.self) { try library.rename(library.scenes[1].id, to: "my desk") }
    #expect(throws: CameraError.self) { try library.rename(original.id, to: "   ") }
    let first = try library.duplicate(original.id)
    let second = try library.duplicate(original.id)
    #expect(first.id != second.id && first.recipe.name != second.recipe.name)
    try library.delete(first.id)
    #expect(throws: CameraError.self) { try library.save(id: first.id, recipe: first.recipe, includesGrade: true) }
    let reopened = SceneLibrary(directory: directory)
    #expect(reopened.problem == nil && reopened.scenes == library.scenes)
    #expect(try Data(contentsOf: directory.appendingPathComponent("sets.v2.json")) == slot)
}

@Test @MainActor func sharedSceneIsPortableAndNeverImportsLocalIdentifiersOrNotes() throws {
    let directory = try sceneDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = SceneLibrary(directory: directory)
    let file = directory.appendingPathComponent("share.json")
    var recipe = Recipe.day[1]
    recipe.about = "Private brief"
    recipe.room = "Private location"
    recipe.pictureID = UUID()
    recipe.cameraProfile = CameraSource.fuji.id
    recipe.cameraName = "Private body serial"
    recipe.camera = ["iso": "400", "compensation": "-0.33 EV", "kelvin": "4500 K"]
    recipe.lights = [
        .init(role: "key", change: .init(brightness: 30, colour: .white(4500))),
        .init(role: "background", change: .init(brightness: 0.4, colour: .rgb(12, 34, 56)), required: false)
    ]
    for grade in [true, false] {
        let saved = try library.save(recipe: recipe, includesGrade: grade)
        try library.exportScene(saved.id, to: file)
        let data = try Data(contentsOf: file)
        let json = String(decoding: data, as: UTF8.self)
        #expect(!json.contains("Private") && !json.contains("pictureID") && !json.contains(saved.id.uuidString))
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["id"] = saved.id.uuidString
        object["pictureID"] = UUID().uuidString
        object["room"] = "Do not copy"
        object["bindings"] = ["key": "private endpoint"]
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        let imported = try library.importScene(from: file)
        #expect(imported.id != saved.id && imported.recipe.name != saved.recipe.name)
        #expect(imported.recipe.room.isEmpty && imported.recipe.about.isEmpty && imported.recipe.pictureID == nil)
        #expect(imported.recipe.camera == recipe.camera && imported.recipe.cameraProfile == recipe.cameraProfile)
        #expect(imported.recipe.lights == recipe.lights && imported.includesGrade == grade)
        #expect(imported.recipe.adjust == (grade ? recipe.adjust : nil))
        try library.delete(saved.id)
    }
}

@Test @MainActor func invalidSceneImportsNeverAlterExistingArchive() throws {
    let directory = try sceneDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = SceneLibrary(directory: directory)
    let file = directory.appendingPathComponent("share.json")
    let archive = directory.appendingPathComponent("scenes.v1.json")
    let saved = try library.save(recipe: Recipe.day[1], includesGrade: true)
    let original = try Data(contentsOf: archive)
    try library.exportScene(saved.id, to: file)
    let raw = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    let key: [String: Any] = ["role": "key", "change": ["brightness": 45], "required": true]
    let invalid: [[String: Any]] = [
        ["version": 23], ["name": "Bad\nname"], ["camera": ["startRecording": "true"]],
        ["camera": ["kelvin": "22000 K"]], ["adjust": ["fade": -1]], ["adjust": ["contrast": 101]], ["lights": [key, key]],
        ["lights": [["role": "fill", "change": ["brightness": 101], "required": true]]],
        ["lights": [["role": "abc123", "change": ["power": false], "required": true]]]
    ]
    for replacement in invalid {
        let data = try JSONSerialization.data(withJSONObject: raw.merging(replacement) { _, new in new })
        try data.write(to: file)
        #expect(throws: (any Error).self) { try library.importScene(from: file) }
    }
    try Data(repeating: 32, count: 65537).write(to: file)
    #expect(throws: CameraError.self) { try library.importScene(from: file) }
    #expect(throws: CameraError.self) { try library.exportScene(saved.id, to: archive) }
    #expect(throws: CameraError.self) { try library.exportScene(saved.id, to: directory.appendingPathComponent("sets.v2.json")) }
    for path in ["script.json", "rig.json", "prompter.v1.json", "Takes/record.json", "Scene Images/reference.jpg"] {
        let owned = directory.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: owned.deletingLastPathComponent(), withIntermediateDirectories: true)
        let marker = Data("keep".utf8)
        try marker.write(to: owned)
        #expect(throws: CameraError.self) { try library.exportScene(saved.id, to: owned) }
        #expect(try Data(contentsOf: owned) == marker)
    }
    #expect(library.scenes == [saved])
    #expect(try Data(contentsOf: archive) == original)
}

@Test @MainActor func sceneExportPreservesTakeFlagsArchive() throws {
    let directory = try sceneDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = SceneLibrary(directory: directory)
    let saved = try library.save(recipe: Recipe.day[1], includesGrade: true)
    let flags = directory.appendingPathComponent("take-flags.v1.json")
    let original = Data(#"{"version":1,"flagged":["B1A3AEE2-C4BD-45B2-A632-4BBA239E6101"]}"#.utf8)
    try original.write(to: flags, options: .withoutOverwriting)

    for name in ["take-flags.v1.json", "TAKE-FLAGS.V1.JSON"] {
        let target = directory.appendingPathComponent(name)
        #expect(throws: CameraError.self) { try library.exportScene(saved.id, to: target) }
        let remaining = try Data(contentsOf: flags)
        #expect(remaining == original)
    }
}

@Test @MainActor func sceneReferencesSurviveRenamesCopiesAndReplacement() throws {
    let directory = try sceneDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = SceneLibrary(directory: directory)
    let context = try #require(CGContext(data: nil, width: 16, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
                                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    let image = try #require(context.makeImage())
    let saved = try library.save(recipe: Recipe.day[0], includesGrade: false, picture: image)
    let url = try #require(library.pictureURL(for: saved))
    try library.rename(saved.id, to: "Desk")
    let copy = try library.duplicate(saved.id)
    let updated = try library.save(id: saved.id, recipe: Recipe.night[0], includesGrade: true, picture: image)
    #expect(updated.id == saved.id && library.pictureURL(for: updated) != url)
    try library.delete(saved.id)
    let reopened = SceneLibrary(directory: directory)
    #expect(reopened.pictureURL(for: copy) == url)
    #expect(NSImage(contentsOf: url) != nil)
    try reopened.delete(copy.id)
    #expect(!FileManager.default.fileExists(atPath: url.path))
}

@Test @MainActor func brokenSceneArchiveIsProtectedAndDemoLibraryIsInMemory() throws {
    let directory = try sceneDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = directory.appendingPathComponent("scenes.v1.json")
    for raw in ["bad JSON", #"{"version":99,"scenes":[]}"#] {
        let bytes = Data(raw.utf8)
        try bytes.write(to: store)
        let library = SceneLibrary(directory: directory)
        #expect(library.problem != nil)
        #expect(throws: CameraError.self) { try library.save(recipe: Recipe.day[0], includesGrade: true) }
        let demo = SceneLibrary(directory: directory, enabled: false)
        try demo.save(recipe: Recipe.day[0], includesGrade: true)
        #expect(demo.problem == nil && demo.scenes.count == 1)
        #expect(try Data(contentsOf: store) == bytes)
    }
}

@Test @MainActor func staleSceneEditCannotDeleteCurrentLibraryOrItsSharedReference() throws {
    let directory = try sceneDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = SceneLibrary(directory: directory)
    let context = try #require(CGContext(data: nil, width: 12, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
                                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    let image = try #require(context.makeImage())
    let original = try first.save(recipe: Recipe.day[1], includesGrade: true, picture: image)
    let stale = SceneLibrary(directory: directory)
    let copy = try first.duplicate(original.id)
    #expect(throws: StudioStorage.Conflict.self) { try stale.delete(original.id) }
    let reopened = SceneLibrary(directory: directory)
    #expect(reopened.scenes == first.scenes && reopened.pictureURL(for: copy) != nil)
    #expect(stale.scenes == [original] && stale.problem != nil)
}

@Test @MainActor func sceneFilesKeepPortableCameraModelWithoutItsHelper() throws {
    let directory = try sceneDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = SceneLibrary(directory: directory)
    let file = directory.appendingPathComponent("phone.json")
    let fields: [String: Any] = ["version": 1, "name": "Phone", "camera": ["iso": "400"], "lights": []]
    for id in [CameraSource.blackmagic.id, nil] {
        var raw = fields
        raw["cameraProfile"] = id
        try JSONSerialization.data(withJSONObject: raw).write(to: file)
        let scene = try library.importScene(from: file)
        #expect(scene.recipe.cameraProfile == id)
        try library.exportScene(scene.id, to: file)
        let shared = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(shared["cameraProfile"] as? String == id)
    }
    var unknown = fields
    unknown["cameraProfile"] = "unknown.camera"
    try JSONSerialization.data(withJSONObject: unknown).write(to: file)
    #expect(throws: CameraError.self) { try library.importScene(from: file) }
    #expect(library.scenes.count == 2)
}
