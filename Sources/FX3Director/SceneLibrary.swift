import AppKit
import Combine
import StudioCore

struct NamedScene: Identifiable, Codable, Equatable {
    let id: UUID
    var recipe: Recipe
    let includesGrade: Bool
}

/// Named scenes and their reference images are separate from the eight quick sets.
@MainActor final class SceneLibrary: ObservableObject {
    @Published private(set) var scenes: [NamedScene] = []
    private var lastSetupID: UUID?
    var lastSetup: NamedScene? {
        scenes.first { $0.id == lastSetupID } ?? scenes.last
    }
    var suggestedName: String { availableName("My setup") }
    @Published private(set) var problem: String?
    private let store: StudioStorage.ArchiveFile?

    private struct Archive: Codable, Equatable {
        let version: Int
        let scenes: [NamedScene]
        var lastSetupID: UUID?
    }

    /// Explicit allowlist. Never serialize the local Recipe, device bindings or picture IDs for sharing.
    private struct SharedScene: Codable, Equatable {
        let version: Int
        let name: String
        let camera: [String: String]
        let cameraProfile: String?
        let lights: [SceneLight]
        let grade: Grade?
        let adjust: Adjust?
    }

    init(directory: URL? = StudioStorage.directory, enabled: Bool = true) {
        store = enabled ? directory.map { StudioStorage.ArchiveFile($0.appendingPathComponent("scenes.v1.json")) } : nil
        do {
            guard let archive = try store?.load(Archive.self) else { return }
            guard archive.version == 1,
                  Set(archive.scenes.map(\.id)).count == archive.scenes.count,
                  Set(archive.scenes.map { $0.recipe.name.lowercased() }).count == archive.scenes.count
            else { throw CameraError("Invalid scene library.") }
            for scene in archive.scenes { try validate(scene) }
            scenes = archive.scenes
            lastSetupID = archive.lastSetupID
        } catch {
            problem = "Could not open the scene library. The original file is unchanged. Check scenes.v1.json in Application Support."
        }
    }

    private func validate(_ scene: NamedScene) throws {
        let r = scene.recipe
        guard !r.name.isEmpty, r.name.count <= 80, r.name.utf8.count <= 512,
              r.name == r.name.trimmingCharacters(in: .whitespacesAndNewlines),
              r.name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            throw CameraError("Give the scene a single-line name of 1 to 80 characters.")
        }
        guard scene.includesGrade || !r.camera.isEmpty || !r.sceneLights.isEmpty else {
            throw CameraError("Include camera settings, a light or a look in the scene.")
        }
        if r.adjust?.valid == false {
            throw CameraError("The scene’s colour correction is out of range.")
        }
        for (key, value) in r.camera {
            guard Setting(rawValue: key) != nil || key == "compensation",
                  value.utf8.count <= 128, !value.hasPrefix("Photo"),
                  value.rangeOfCharacter(from: .controlCharacters) == nil,
                  let option = CameraReadout(id: key, title: key, value: value).option(value) else {
                throw CameraError("The scene contains an invalid camera setting.")
            }
            if case .kelvin(let k) = option.value, !(1000...20000).contains(k) {
                throw CameraError("The scene’s white balance temperature is out of range.")
            }
        }
        // Broad format limits only. The selected session validates device-specific steps at recall.
        let limits = LightCapabilities(power: true, intensity: 0...100, intensityStep: 0.1,
                                       kelvin: 1000...20000, hue: 0...360, rgb: true, rgbw: true)
        var roles = Set<String>()
        for light in r.sceneLights {
            guard StudioLighting.roles.contains(light.role), roles.insert(light.role).inserted else {
                throw CameraError("The scene has an unknown or repeated light role.")
            }
            try limits.validate(light.change)
        }
    }

    private func find(_ id: UUID) throws -> NamedScene {
        guard let scene = scenes.first(where: { $0.id == id }) else { throw CameraError("This scene no longer exists.") }
        return scene
    }

    private func availableName(_ base: String) -> String {
        let used = Set(scenes.map { $0.recipe.name.lowercased() })
        var name = base, number = 1
        while used.contains(name.lowercased()) {
            number += 1
            let suffix = " \(number)"
            name = String(base.prefix(80 - suffix.count)) + suffix
        }
        return name
    }

    private func imageURL(_ id: UUID) -> URL? {
        store?.url.deletingLastPathComponent().appendingPathComponent("Scene Images", isDirectory: true)
            .appendingPathComponent(id.uuidString + ".jpg")
    }

    func pictureURL(for scene: NamedScene) -> URL? {
        guard let id = scene.recipe.pictureID, let url = imageURL(id),
              FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        return url
    }

    /// Pictures are immutable. Duplicates can share a JPEG until the last reference goes away.
    private func commit(_ updated: [NamedScene], savedSetup: UUID? = nil) throws {
        if let problem { throw CameraError(problem) }
        let latest = savedSetup ?? updated.first(where: { $0.id == lastSetupID })?.id
        do { try store?.save(Archive(version: 1, scenes: updated, lastSetupID: latest)) }
        catch let uncertain as StudioStorage.ArchiveFile.WriteMayHaveChanged {
            problem = uncertain.localizedDescription
            throw uncertain
        }
        catch let cleanup as StudioStorage.ArchiveFile.CandidateCleanupFailed {
            // Keep the private-draft warning visible even if the operation is
            // retried or its transient error banner is dismissed.
            problem = cleanup.localizedDescription
            throw cleanup
        }
        catch let conflict as StudioStorage.Conflict {
            problem = conflict.localizedDescription
            throw conflict
        }
        let unused = Set(scenes.compactMap(\.recipe.pictureID)).subtracting(updated.compactMap(\.recipe.pictureID))
        lastSetupID = latest
        scenes = updated
        for id in unused {
            if let url = imageURL(id) { try? FileManager.default.removeItem(at: url) }
        }
    }

    @discardableResult
    func save(id: UUID? = nil, recipe: Recipe, includesGrade: Bool, picture: CGImage? = nil,
              rememberSetup: Bool = false) throws -> NamedScene {
        var copy = recipe.portable
        copy.name = copy.name.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.pictureID = try id.flatMap { try find($0).recipe.pictureID }
        return try put(.init(id: id ?? UUID(), recipe: copy, includesGrade: includesGrade), picture: picture,
                       rememberSetup: rememberSetup)
    }

    private func put(_ scene: NamedScene, picture: CGImage? = nil, rememberSetup: Bool = false) throws -> NamedScene {
        if let problem { throw CameraError(problem) }
        try validate(scene)
        guard !scenes.contains(where: { $0.id != scene.id && $0.recipe.name.lowercased() == scene.recipe.name.lowercased() })
        else { throw CameraError("There is already a scene with this name.") }

        var scene = scene
        let imageID = UUID()
        var staged: URL?
        if let picture, let url = imageURL(imageID) {
            guard let jpeg = StudioJPEG.encode(picture, width: 640) else { throw CameraError("Cannot encode the scene picture.") }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try jpeg.write(to: url, options: .withoutOverwriting)
            staged = url
            scene.recipe.pictureID = imageID
        }
        var updated = scenes
        if let index = updated.firstIndex(where: { $0.id == scene.id }) { updated[index] = scene }
        else { updated.append(scene) }
        do { try commit(updated, savedSetup: rememberSetup ? scene.id : nil) }
        catch let uncertain as StudioStorage.ArchiveFile.WriteMayHaveChanged {
            // The installed archive may refer to this picture. Retain it as
            // well as every old picture until the operator checks the library.
            throw uncertain
        }
        catch let cleanup as StudioStorage.ArchiveFile.CandidateCleanupFailed {
            // No archive was installed; remove only this staged image and
            // propagate the archive's private-temporary-file guidance.
            if let staged { try? FileManager.default.removeItem(at: staged) }
            throw cleanup
        }
        catch {
            if let staged { try? FileManager.default.removeItem(at: staged) }
            throw error
        }
        return scene
    }

    func rename(_ id: UUID, to name: String) throws {
        var scene = try find(id)
        scene.recipe.name = name
        try save(id: id, recipe: scene.recipe, includesGrade: scene.includesGrade)
    }

    func duplicate(_ id: UUID) throws -> NamedScene {
        let scene = try find(id)
        var recipe = scene.recipe
        recipe.name = availableName(String(recipe.name.prefix(75)) + " copy")
        return try put(.init(id: UUID(), recipe: recipe, includesGrade: scene.includesGrade))
    }

    func delete(_ id: UUID) throws {
        _ = try find(id)
        try commit(scenes.filter { $0.id != id })
    }

    func exportScene(_ id: UUID, to url: URL) throws {
        let scene = try find(id), recipe = scene.recipe
        guard url.isFileURL else { throw CameraError("Choose a JSON file for the shared scene.") }
        let directory = (store?.url.deletingLastPathComponent() ?? StudioStorage.directory).resolvingSymlinksInPath()
        let target = url.resolvingSymlinksInPath()
        let parent = target.deletingLastPathComponent()
        let reserved = ["scenes.v1.json", "sets.v2.json", "sets.json", "script.json", "rig.json", "prompter.v1.json",
                        "take-flags.v1.json"]
        if (parent.path == directory.path && reserved.contains(target.lastPathComponent.lowercased())) ||
            (parent.deletingLastPathComponent().path == directory.path &&
             ["takes", "scene images"].contains(parent.lastPathComponent.lowercased())) {
            throw CameraError("Choose a separate file for export to protect saved studio data.")
        }
        let profile = CameraSource.sceneSources.first { source in
            if let id = recipe.cameraProfile { return id == source.id }
            return (recipe.cameraName ?? CameraSource.sony.rawValue) == source.rawValue
        }
        guard recipe.camera.isEmpty || profile != nil ||
                (recipe.cameraProfile == nil && recipe.camera["mode"] == nil && recipe.camera["profile"] == nil) else {
            throw CameraError("This scene uses an unsupported camera model.")
        }
        let shared = SharedScene(version: 1, name: recipe.name, camera: recipe.camera,
                                 cameraProfile: recipe.camera.isEmpty ? nil : profile?.id,
                                 lights: recipe.sceneLights, grade: scene.includesGrade ? recipe.grade : nil,
                                 adjust: scene.includesGrade ? recipe.adjust : nil)
        try StudioStorage.save(shared, at: url)
    }

    func importScene(from url: URL) throws -> NamedScene {
        guard url.isFileURL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CameraError("Choose a scene JSON file.")
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let limit = 64 * 1024
        guard let data = try file.read(upToCount: limit + 1), data.count <= limit,
              let shared = try? JSONDecoder().decode(SharedScene.self, from: data), shared.version == 1,
              shared.grade != nil || shared.adjust == nil else {
            throw CameraError("This file is not a supported scene.")
        }
        let profile = CameraSource.sceneSources.first { $0.id == shared.cameraProfile }
        guard profile != nil || (shared.cameraProfile == nil && shared.camera["mode"] == nil && shared.camera["profile"] == nil) else {
            throw CameraError("This scene uses an unsupported camera model.")
        }
        let name = shared.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let recipe = Recipe(name: availableName(name), about: "", room: "", camera: shared.camera,
                            grade: shared.grade ?? .off, adjust: shared.adjust, cameraName: profile?.rawValue ?? (shared.camera.isEmpty ? nil : "Generic"),
                            cameraProfile: profile?.id, lights: shared.lights)
        return try save(recipe: recipe, includesGrade: shared.grade != nil)
    }
}
