import AppKit
import StudioCore

/// A suggestion belongs to the exact observation from which it was made.
struct ProposalBaseline {
    let camera: CameraSnapshot
    let cameraAIEnabled: Bool
    let profile: UUID
    let lights: LightBaseline
    let preview: FrameStore.Source?
    let grade: Grade
    let adjust: Adjust
}

extension Director {
    var cameraAIEnabled: Bool { lighting.cameraAIEnabled(camera.source.id) }

    var proposalBaseline: ProposalBaseline {
        .init(camera: camera.cameraSnapshot, cameraAIEnabled: cameraAIEnabled, profile: lighting.activeProfile.id,
              lights: lighting.aiBaseline, preview: frames.stamp?.source, grade: frames.grade, adjust: frames.adjust)
    }
    var editableSettings: [Setting] {
        guard !editsLocked, camera.isReady, cameraAIEnabled else { return [] }
        return Setting.allCases.filter { key in
            if key == .kelvin && camera.kelvinHint != nil { return camera.options(.wb).contains("Kelvin") }
            return camera.options(key).contains { !$0.hasPrefix("Photo") }
        }
    }

    func apply(_ changes: [Look.Change], _ lights: [ProposedLight], _ grade: String,
               baseline: ProposalBaseline) async throws {
        try Task.checkCancellation()
        guard let look = Grade(rawValue: grade), baseline.camera == camera.cameraSnapshot,
              baseline.profile == lighting.activeProfile.id,
              baseline.preview == frames.stamp?.source, frames.live != nil,
              baseline.grade == frames.grade, baseline.adjust == frames.adjust else {
            throw CameraError("The camera, equipment profile or preview changed. Request a fresh look.")
        }
        if editsLocked {
            guard changes.isEmpty, lights.isEmpty, look == frames.grade else { throw AIError.invalidAnswer }
            return
        }
        // A delayed response needs permission both at request time and now.
        if !changes.isEmpty && (!baseline.cameraAIEnabled || !cameraAIEnabled) {
            throw CameraError("AI camera control was off or changed. Request a fresh look.")
        }
        let offered = Set(editableSettings)
        var values: [String: String] = [:]
        for change in changes {
            guard offered.contains(change.setting), !change.value.hasPrefix("Photo"),
                  values.updateValue(change.value, forKey: change.setting.rawValue) == nil,
                  camera.exactTarget(change.setting, value: change.value) != nil else { throw AIError.invalidAnswer }
        }
        let plan = try lights.isEmpty ? nil : lighting.plan(lights, baseline: baseline.lights)
        try await execute(values, plan: plan, grade: look, adjust: frames.adjust, automated: true)
    }

    /// Local recall is independent of coaching, OBS format and the recording destination.
    func use(_ slot: Slot) {
        start("Applying \(slot.rawValue)") { [self] in try await apply(sets.recipe(for: slot)) }
    }

    func apply(_ recipe: Recipe) async throws {
        let plan = try recipe.sceneLights.isEmpty ? nil : lighting.plan(recipe.sceneLights)
        let compatible = compatibleSettings(recipe)
        let skipped = recipe.camera.keys.filter { compatible[$0] == nil }.sorted()
        if !skipped.isEmpty { say(.change, "Unavailable on this camera. Skipping " + skipped.joined(separator: ", ")) }
        try await execute(compatible, plan: plan, grade: recipe.grade, adjust: recipe.adjust ?? .none)
    }

    func compatibleSettings(_ recipe: Recipe) -> [String: String] {
        recipe.forCamera(camera).filter { key, value in
            guard let setting = Setting(rawValue: key) else { return key == "compensation" }
            if setting == .kelvin, camera.value(.wb) != "Kelvin", camera.options(.wb).contains("Kelvin") {
                return camera.usesTether || camera.exactTarget(setting, value: value) != nil
            }
            return camera.exactTarget(setting, value: value) != nil
        }
    }

    func execute(_ values: [String: String], plan: LightPlan?, grade: Grade, adjust: Adjust,
                 includesGrade: Bool = true, tracking: SceneRecovery? = nil, automated: Bool = false,
                 onCameraSend: (@MainActor (String) throws -> Void)? = nil,
                 lightPermission: @escaping @MainActor () -> Bool = { true },
                 separateLightRestore: Bool = false) async throws {
        let session = camera.sessionID
        let source = camera.source.id
        let profile = lighting.activeProfile.id
        func dispatchCheck(_ field: String) -> CameraWriteCheck? {
            guard let onCameraSend else { return nil }
            return { try onCameraSend(field) }
        }
        func check() throws {
            try Task.checkCancellation()
            if !values.isEmpty {
                try checkProfileCamera()
                if automated && !cameraAIEnabled {
                    throw CameraError("AI camera control is off. Check the current camera settings.")
                }
            } else if let problem = lighting.profileFreshnessProblem { throw CameraError(problem) }
            guard !editsLocked, session == camera.sessionID, source == camera.source.id,
                  profile == lighting.activeProfile.id else {
                throw CameraError("Settings are locked or the session changed. Check the most recent readings.")
            }
        }
        try check()
        var ordered = values
        if let kelvin = ordered["kelvin"] {
            guard ordered["wb"] == nil || ordered["wb"] == "Kelvin" else { throw AIError.invalidAnswer }
            if camera.value(.wb) != "Kelvin" { ordered["wb"] = "Kelvin" }
            guard let value = Int(kelvin.filter(\.isNumber)), (1000...20000).contains(value) else {
                throw CameraError("Invalid white balance temperature.")
            }
        }
        if let target = ordered["compensation"], camera.row("compensation")?.choices.contains(target) != true {
            throw CameraCommandError.stale
        }
        // Validate the entire plan before the first write. Some bodies expose
        // their temperature descriptor only after switching to Kelvin.
        for key in Setting.allCases {
            guard let value = ordered[key.rawValue], camera.value(key) != value else { continue }
            if key == .kelvin && ordered["wb"] == "Kelvin" && camera.value(.wb) != "Kelvin" && camera.usesTether { continue }
            guard !value.hasPrefix("Photo"), camera.exactTarget(key, value: value) != nil else {
                throw CameraError("\(key.title) cannot be set to \(value) on this camera.")
            }
        }
        for key in Setting.allCases {
            guard let value = ordered[key.rawValue], camera.value(key) != value else { continue }
            try check()
            let before = camera.value(key)
            let result = try await camera.setExact(key, to: value, onSend: dispatchCheck(key.rawValue), beforeWrite: check)
            tracking?.confirmedCamera[key.rawValue] = result
            say(.change, "\(key.title) \(before) → \(result)")
        }
        if let target = ordered["compensation"] {
            try check()
            guard let field = camera.row("compensation"), field.choices.contains(target) else { throw CameraCommandError.stale }
            if field.value != target {
                let result = try await camera.set(field, to: target, onSend: dispatchCheck("compensation"))
                tracking?.confirmedCamera["compensation"] = result
                say(.change, "Compensation \(field.value) → \(result)")
            }
        }
        try check()
        if let plan {
            let report = await lighting.apply(plan, rememberLights: tracking == nil || separateLightRestore,
                                              permitted: lightPermission)
            tracking?.lights = report
            for message in report.messages { say(.change, message) }
            try report.requireSuccess()
        }
        try check()
        let lookChanged = adjust != frames.adjust || grade != frames.grade
        // A failed OBS update can leave the local preview ahead of OBS.
        if includesGrade && (lookChanged || (tracking != nil && obs.isReady)) {
            if adjust != frames.adjust { keep(adjust) }
            if lookChanged { tracking?.newLook = SceneLook(grade: grade, adjust: adjust) }
            try await setGrade(grade)
        }
    }

    func currentRecipe(name: String) -> Recipe {
        var values: [String: String] = [:]
        for key in Setting.allCases {
            if key == .kelvin && camera.value(.wb) != "Kelvin" { continue }
            let value = camera.value(key)
            if camera.options(key).contains(value), !value.hasPrefix("Photo") { values[key.rawValue] = value }
        }
        if let ev = camera.row("compensation"), ev.choices.contains(ev.value) { values[ev.id] = ev.value }
        return Recipe(name: name, about: "Saved by you", room: "As in the reference picture.",
                      camera: values, grade: frames.grade, adjust: frames.adjust == .none ? nil : frames.adjust,
                      cameraName: camera.source.rawValue, cameraProfile: camera.source.id, lights: lighting.snapshot())
    }

    func save(to slot: Slot) {
        do {
            var draft = try captureScene()
            draft.name = "My \(slot.rawValue)"
            var recipe = draft.recipe
            guard draft.picture != nil || !recipe.camera.isEmpty || !recipe.sceneLights.isEmpty else {
                throw CameraError(draft.warnings.first ?? "Connect a camera or assign a light before saving.")
            }
            // Reserve a unique path for a later reference even without a preview.
            if draft.picture == nil { recipe.pictureID = UUID() }
            sets.request(slot, recipe: recipe, image: draft.picture, warnings: draft.warnings)
            if sets.problem == nil && sets.pending == nil { reportSetSaved(slot) }
        } catch {
            sets.report(error.localizedDescription)
            say(.problem, error.localizedDescription)
        }
    }

    func reportSetSaved(_ slot: Slot) {
        say(.change, persists ? "Saved as \(slot.rawValue)." : "Saved as \(slot.rawValue) for this demo only.")
    }
}
