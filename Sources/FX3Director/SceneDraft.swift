import AppKit
import StudioCore

/// One frozen snapshot for both saving and selective recall. Excluded fields
/// are absent from the command, so another lamp setting cannot be reset.
struct SceneDraft {
    let id: UUID?
    let source: Recipe
    let offersGrade: Bool
    var name: String
    var cameraKeys: Set<String>
    var patches: [String: LightPatch]
    var required: Set<String>
    var includesGrade: Bool
    var picture: CGImage?
    var keepPicture = false
    var warnings = [String]()
    var removals = [String]()

    init(_ recipe: Recipe, id: UUID? = nil, includesGrade: Bool = true) {
        self.id = id
        source = recipe.portable
        name = recipe.name
        cameraKeys = Set(recipe.camera.keys)
        patches = Dictionary(recipe.sceneLights.map { ($0.role, $0.change) }, uniquingKeysWith: { first, _ in first })
        required = Set(recipe.sceneLights.filter(\.required).map(\.role))
        offersGrade = includesGrade
        self.includesGrade = includesGrade
    }

    var recipe: Recipe {
        var result = source
        result.name = name
        result.camera = source.camera.filter { cameraKeys.contains($0.key) }
        if result.camera.isEmpty {
            result.cameraName = nil
            result.cameraProfile = nil
        }
        result.lights = source.sceneLights.compactMap { light in
            guard let patch = patches[light.role], !patch.isEmpty else { return nil }
            return SceneLight(role: light.role, change: patch, required: required.contains(light.role))
        }
        if !includesGrade { result.grade = .off; result.adjust = nil }
        result.pictureID = nil
        return result
    }

    var empty: Bool {
        !includesGrade && cameraKeys.isEmpty && !patches.values.contains { !$0.isEmpty }
    }
}

extension Recipe {
    /// A fresh snapshot can be incomplete even when the camera is connected.
    func removals(from old: Recipe) -> [String] {
        var messages = [String]()
        let missing = old.camera.keys.filter { camera[$0] == nil }.sorted().map(sceneSettingTitle)
        if !missing.isEmpty {
            messages.append("Camera settings will be removed (\(missing.joined(separator: ", "))).")
        }
        for light in old.sceneLights {
            guard let current = sceneLights.first(where: { $0.role == light.role }) else {
                messages.append("\(light.role.capitalized) will be removed.")
                continue
            }
            let kept = light.change.previousValues(in: current.change)
            if (kept.power == nil) != (light.change.power == nil) ||
                (kept.brightness == nil) != (light.change.brightness == nil) ||
                (kept.colour == nil) != (light.change.colour == nil) {
                messages.append("\(light.role.capitalized) has unavailable settings that will be removed.")
            }
        }
        return messages
    }
}

extension Director {
    func captureScene(replacing previous: NamedScene? = nil) throws -> SceneDraft {
        if let problem = lighting.profileFreshnessProblem { throw CameraError(problem) }
        guard busy == nil, !editsLocked, takeSince == nil, lighting.canEditProfiles, !camera.demo || !persists else {
            throw CameraError("Finish the current operation before saving a scene.")
        }
        var snapshot = currentRecipe(name: previous?.recipe.name ?? "")
        var messages = [String]()
        if !snapshot.camera.isEmpty {
            do { try checkProfileCamera() }
            catch {
                messages.append("Camera omitted. " + error.localizedDescription)
                snapshot.camera = [:]
            }
        }
        let missing = Set(lighting.bindings.keys).subtracting(snapshot.sceneLights.map(\.role))
        for role in missing.sorted() {
            messages.append("\(role.capitalized) omitted. Connect the light and confirm its reading first.")
        }
        let unassigned = lighting.endpoints.filter { lighting.role(for: $0.id) == nil }.map(lighting.name)
        if !unassigned.isEmpty {
            let names = unassigned.prefix(3).joined(separator: ", ")
            let more = unassigned.count > 3 ? " and \(unassigned.count - 3) more" : ""
            messages.append("Unassigned lights omitted (\(names)\(more)). Assign roles in Lights to include them.")
        }
        var draft = SceneDraft(snapshot, id: previous?.id)
        draft.picture = frames.graded
        if let previous {
            // Updating from current readings keeps the user's previous mask.
            // Make omitted settings explicit before the user replaces a scene.
            let old = previous.recipe
            draft.includesGrade = previous.includesGrade
            draft.cameraKeys.formIntersection(old.camera.keys)
            draft.removals = snapshot.removals(from: old)
            draft.patches = [:]
            for light in old.sceneLights {
                if let value = snapshot.sceneLights.first(where: { $0.role == light.role }) {
                    draft.patches[light.role] = light.change.previousValues(in: value.change)
                    if !light.required { draft.required.remove(light.role) }
                }
            }
        }
        draft.warnings = messages + draft.removals
        return draft
    }
}
