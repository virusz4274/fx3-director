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
    // These live only in the editor. Portable recipes contain roles, never device identities.
    var capturedProfile: EquipmentProfile?
    var suggestedLights = [String: LightEndpoint]()
    var lightNames = [String: String]()

    var summary: String {
        let count = recipe.sceneLights.count
        var included = [String]()
        if !cameraKeys.isEmpty { included.append(source.cameraName ?? "Camera") }
        if count > 0 { included.append(count == 1 ? "1 light" : "\(count) lights") }
        if includesGrade { included.append("Monitor look") }
        return included.isEmpty ? "Nothing selected" : included.joined(separator: " · ")
    }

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
    func captureScene(replacing previous: NamedScene? = nil, suggestRoles: Bool = false) throws -> SceneDraft {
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
        let unassigned = lighting.endpoints.filter { lighting.role(for: $0.id) == nil }
        var suggestions = [String: LightEndpoint]()
        if suggestRoles {
            // An unbound role from the old scene is still missing. Never let a
            // different lamp silently inherit its settings during an update.
            let reserved = Set(previous?.recipe.sceneLights.map(\.role) ?? [])
            var available = StudioLighting.roles.filter { lighting.bindings[$0] == nil && !reserved.contains($0) }
            var candidates = [LightEndpoint]()
            for light in unassigned {
                guard unassigned.filter({ $0.id == light.id }).count == 1, !light.reading.isEmpty,
                      (try? light.validate(light.reading)) != nil else {
                    messages.append("\(lighting.name(for: light)) omitted. Check its connection and reading.")
                    continue
                }
                candidates.append(light)
            }
            // A name can suggest a label. Only the exact endpoint and session can bind it.
            for light in candidates {
                let words = lighting.name(for: light).lowercased().split { !$0.isLetter }
                if let index = available.firstIndex(where: { role in
                    words.contains(Substring(role)) || (role == "background" && words.contains("backlight"))
                }) {
                    suggestions[available.remove(at: index)] = light
                }
            }
            for light in candidates where !suggestions.values.contains(where: { $0.id == light.id }) {
                guard !available.isEmpty else {
                    messages.append("\(lighting.name(for: light)) omitted. All eight light roles are in use.")
                    continue
                }
                suggestions[available.removeFirst()] = light
            }
            snapshot.lights = snapshot.sceneLights + suggestions.keys.sorted().compactMap { role in
                suggestions[role].map { SceneLight(role: role, change: $0.reading) }
            }
        } else if !unassigned.isEmpty {
            let names = unassigned.prefix(3).map(lighting.name).joined(separator: ", ")
            let more = unassigned.count > 3 ? " and \(unassigned.count - 3) more" : ""
            messages.append("Unassigned lights omitted (\(names)\(more)). Assign roles in Lights or choose Save this setup in Studio.")
        }
        var draft = SceneDraft(snapshot, id: previous?.id)
        if suggestRoles {
            draft.capturedProfile = lighting.activeProfile
            draft.suggestedLights = suggestions
            if previous == nil { draft.name = sceneLibrary.suggestedName }
            for light in snapshot.sceneLights {
                if let device = suggestions[light.role] ?? (try? lighting.baseline.endpoint(for: light.role)) {
                    draft.lightNames[light.role] = lighting.name(for: device)
                }
            }
        }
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
        if suggestRoles, previous == nil, snapshot.camera.isEmpty, snapshot.sceneLights.isEmpty {
            messages.append("Only the monitor look is available. Connect a camera or light to include its settings.")
        }
        draft.warnings = messages + draft.removals
        return draft
    }

    func saveSetup(_ draft: SceneDraft) throws -> NamedScene {
        guard !libraryLocked, !draft.empty else { throw CameraError("Check your settings and try saving again.") }
        let included = Set(draft.recipe.sceneLights.map(\.role))
        let additions = draft.suggestedLights.filter { included.contains($0.key) }
        return try lighting.withAssignments(additions, captured: draft.capturedProfile) {
            try sceneLibrary.save(id: draft.id, recipe: draft.recipe, includesGrade: draft.includesGrade,
                                  picture: draft.keepPicture ? draft.picture : nil, rememberSetup: true)
        }
    }
}
