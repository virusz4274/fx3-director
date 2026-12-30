import Foundation
import StudioCore

struct SceneLook: Equatable {
    let grade: Grade
    let adjust: Adjust
}

/// Recompute the reviewed inputs before executing. A new connection or
/// changed reading invalidates the review, even when the label looks identical.
struct SceneReview: Equatable {
    struct Change: Equatable {
        let setting: String
        let current: String
        let requested: String
    }
    let recipe: Recipe
    let includesGrade: Bool
    let recoveryID: UUID?
    let profileID: UUID
    let cameraSourceID: String?
    let camera: CameraSnapshot?
    let cameraTargets: [String: String]
    let lights: LightBaseline
    let look: SceneLook?
    let obsReady: Bool
    let changes: [Change]
    let warnings: [String]
    let problems: [String]
}

extension LightPatch {
    var summary: String {
        var parts: [String] = []
        if let power { parts.append(power ? "On" : "Off") }
        if let brightness { parts.append(brightness.formatted(.number.precision(.fractionLength(0...2))) + "%") }
        switch colour {
        case .white(let k): parts.append("\(k) K")
        case .hsi(let h, let s): parts.append("Hue \(h)°, saturation \(s)%")
        case .rgb(let r, let g, let b): parts.append("RGB \(r), \(g), \(b)")
        case .rgbw(let r, let g, let b, let w): parts.append("RGBW \(r), \(g), \(b), \(w)")
        case nil: break
        }
        return parts.isEmpty ? "Unknown" : parts.joined(separator: " · ")
    }
}

func sceneSettingTitle(_ key: String) -> String {
    switch key {
    case "compensation": "Exposure compensation"
    case "iris": "Aperture"
    case "wb": "White balance"
    case "kelvin": "Temperature"
    default: Setting(rawValue: key)?.title ?? key
    }
}

/// One level of recovery for named scenes. Only writes with confirmed readback
/// and known prior values can be offered, including after a partially applied scene.
@MainActor final class SceneRecovery {
    let id = UUID()
    let profile: UUID
    let session: UUID
    let original: Recipe
    var confirmedCamera: [String: String] = [:]
    var lights: LightReport?
    var newLook: SceneLook?

    init(_ director: Director, name: String) {
        profile = director.lighting.activeProfile.id
        session = director.camera.sessionID
        original = director.currentRecipe(name: name)
    }

    var hasChanges: Bool {
        newLook != nil || confirmedCamera.keys.contains { original.camera[$0] != nil } ||
        lights?.hasRestorableChanges == true
    }

    func previous(_ d: Director) throws -> Recipe {
        // Disconnected tether sources share an idle session, but each has its own saved look.
        let sameCamera = d.camera.sessionID == session && d.camera.source.id == original.cameraProfile
        guard profile == d.lighting.activeProfile.id,
              (confirmedCamera.isEmpty && newLook == nil) || sameCamera,
              newLook == nil || newLook == d.currentLook,
              confirmedCamera.allSatisfy({ d.sceneReading($0.key) == $0.value }) else {
            throw CameraError("The profile, camera or look changed. Check the setup before making further edits.")
        }
        var prior = original
        prior.camera = original.camera.filter { confirmedCamera[$0.key] != nil }
        prior.lights = try lights?.restoreChanges(current: d.lighting.baseline) ?? []
        return prior
    }
}

extension Director {
    var currentLook: SceneLook { .init(grade: frames.grade, adjust: frames.adjust) }

    func sceneReading(_ key: String) -> String {
        if let setting = Setting(rawValue: key) { return camera.value(setting) }
        return camera.row(key)?.value ?? "Unavailable"
    }

    func checkProfileCamera() throws {
        if let problem = lighting.profileFreshnessProblem { throw CameraError(problem) }
        let profile = lighting.activeProfile
        guard let expected = profile.cameraSourceID else { return }
        guard camera.isReady, camera.source.id == expected,
              profile.cameraIdentity == nil || profile.cameraIdentity == camera.stableIdentity else {
            throw CameraError("Connect the camera saved in “\(profile.name)” or choose a matching equipment profile.")
        }
    }

    func review(_ recipe: Recipe, includesGrade: Bool, recoveryID: UUID? = nil) -> SceneReview {
        var changes = [SceneReview.Change](), warnings = [String](), problems = [String]()
        if recipe.camera.isEmpty, let problem = lighting.profileFreshnessProblem { problems.append(problem) }
        if editsLocked || busy != nil || takeSince != nil || (persists && camera.demo) ||
            (!recipe.sceneLights.isEmpty && !lighting.canEditProfiles && lighting.profileFreshnessProblem == nil) {
            problems.append("Finish the current operation or leave camera demo mode before applying.")
        }
        var targets = [String: String]()
        if !recipe.camera.isEmpty {
            do {
                try checkProfileCamera()
                guard camera.isReady else { throw CameraError("Connect a camera or deselect its settings.") }
                targets = compatibleSettings(recipe)
                for key in recipe.camera.keys.sorted() where targets[key] == nil {
                    problems.append("\(sceneSettingTitle(key)) is unavailable at \(recipe.camera[key] ?? ""). Deselect it or change the camera setup.")
                }
                if targets["kelvin"] != nil {
                    if let wb = recipe.camera["wb"], wb != "Kelvin" {
                        problems.append("Temperature requires Kelvin white balance.")
                    }
                    if camera.value(.wb) != "Kelvin" {
                        warnings.append("White balance will switch to Kelvin before temperature is rechecked.")
                    }
                }
                for key in Setting.allCases.map(\.rawValue) + ["compensation"] {
                    guard let target = targets[key] else { continue }
                    changes.append(.init(setting: sceneSettingTitle(key), current: sceneReading(key), requested: target))
                }
            } catch { problems.append(error.localizedDescription) }
        }
        let requests = recipe.sceneLights
        let baseline = lighting.baseline
        let roles = Set(requests.map(\.role))
        let bindings = baseline.bindings.filter { roles.contains($0.key) }
        let endpoints = Set(bindings.values.map(\.endpoint))
        let selected = LightBaseline(bindings: bindings, endpoints: baseline.endpoints.filter { endpoints.contains($0.id) })
        for light in requests {
            do {
                let endpoint = try selected.endpoint(for: light.role)
                try endpoint.validate(light.change)
                changes.append(.init(setting: "\(light.role.capitalized) · \(lighting.name(for: endpoint))",
                                     current: endpoint.reading.summary, requested: light.change.summary))
            } catch {
                let reason = "\(light.role.capitalized) — \(error.localizedDescription)"
                if light.required { problems.append(reason) }
                else { warnings.append("Skipping \(reason)") }
            }
        }
        if problems.isEmpty && !requests.isEmpty {
            do { _ = try lighting.plan(requests) }
            catch { problems.append(error.localizedDescription) }
        }
        if includesGrade {
            let correction = (recipe.adjust ?? Adjust.none) == Adjust.none ? "no corrections" : "with corrections"
            changes.append(.init(setting: "Look", current: frames.grade.rawValue,
                                 requested: "\(recipe.grade.rawValue) · \(correction)"))
            if obs.isReady { warnings.append("The look also updates the connected OBS output.") }
        }
        if changes.isEmpty && problems.isEmpty { problems.append("Select at least one available setting.") }
        let usesCamera = !recipe.camera.isEmpty || includesGrade
        return SceneReview(recipe: recipe, includesGrade: includesGrade, recoveryID: recoveryID,
                           profileID: lighting.activeProfile.id, cameraSourceID: usesCamera ? camera.source.id : nil,
                           camera: usesCamera ? camera.cameraSnapshot : nil,
                           cameraTargets: targets, lights: selected, look: includesGrade ? currentLook : nil,
                           obsReady: includesGrade && obs.isReady, changes: changes, warnings: warnings, problems: problems)
    }

    func reviewRecovery() throws -> SceneReview {
        guard let recovery = sceneRecovery else { throw CameraError("There are no confirmed scene changes to restore.") }
        return review(try recovery.previous(self), includesGrade: recovery.newLook != nil, recoveryID: recovery.id)
    }

    /// No provider, recording or routing action is part of this operation.
    func applyScene(_ checked: SceneReview) async throws -> [String] {
        try Task.checkCancellation()
        if let reason = checked.problems.first { throw CameraError(reason) }
        let recipe = checked.recipe
        let fresh = try checked.recoveryID == nil ? review(recipe, includesGrade: checked.includesGrade) : reviewRecovery()
        guard fresh == checked else { throw CameraError("The setup changed. Review the scene again.") }
        let plan = try recipe.sceneLights.isEmpty ? nil : lighting.plan(recipe.sceneLights)
        let journal = SceneRecovery(self, name: recipe.name)
        let restoring = checked.recoveryID != nil
        let earlier = sceneRecovery
        busy = restoring ? "Restoring settings" : "Applying \(recipe.name)"
        sceneRecovery = nil
        defer {
            if !restoring && journal.hasChanges { sceneRecovery = journal }
            busy = nil
        }
        let target = checked.includesGrade ? SceneLook(grade: recipe.grade, adjust: recipe.adjust ?? .none) : currentLook
        try await execute(checked.cameraTargets, plan: plan, grade: target.grade, adjust: target.adjust,
                          includesGrade: checked.includesGrade, tracking: journal)
        try Task.checkCancellation()
        var result = journal.lights?.messages ?? []
        for (key, requested) in checked.cameraTargets.sorted(by: { $0.key < $1.key }) {
            // A temperature descriptor can arrive only after Kelvin mode is selected.
            // Compare the driver's confirmed token, including its local unit formatting.
            let expected = journal.confirmedCamera[key] ?? requested
            guard sceneReading(key) == expected else { throw CameraError("Check \(sceneSettingTitle(key)). The value changed during recall.") }
            result.append("\(sceneSettingTitle(key)) · \(expected)")
        }
        if checked.includesGrade { result.append("Look · \(frames.grade.rawValue)") }
        // Reapplying the same setup should leave its original restore available.
        // Never revive it after a failed operation, stale session or uncertain reply.
        if !restoring, journal.confirmedCamera.isEmpty, journal.newLook == nil, journal.lights?.isUnchanged != false,
           let earlier, (try? earlier.previous(self)) != nil {
            sceneRecovery = earlier
        }
        return result
    }
}
