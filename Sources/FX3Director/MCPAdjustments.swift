import Foundation
import StudioCore

// Only fixed messages may cross the external boundary. Driver and scene errors can
// contain a user-provided lamp name, an address, a profile name or a local path.
enum MCPAdjustmentError: String, LocalizedError {
    case stale = "stale_snapshot"
    case invalid = "invalid_arguments"
    case denied = "permission_denied"
    case busy
    case blocked = "scene_blocked"
    case unchanged = "no_changes"

    var code: String { rawValue }
    var errorDescription: String? {
        switch self {
        case .stale: return "The setup changed. Read the current settings and lights again."
        case .invalid: return "Use a current light handle and exact, supported values. Specify each control once."
        case .denied: return "Check Allow AI adjustments for the selected equipment in FX3 Director."
        case .busy: return "Wait for the operator to finish the current task and check recording status."
        case .blocked: return "Compare the shared setup and resolve missing equipment or unsupported settings first."
        case .unchanged: return "The requested controls already match. No changes were made."
        }
    }
}

private extension LightPatch {
    var publicValues: AIJSON {
        var values: AIJSON = [:]
        values["power"] = power
        values["brightness"] = brightness
        switch colour {
        case .white(let k): values["kelvin"] = k
        case .hsi(let h, let s): values["hue"] = h; values["saturation"] = s
        case .rgb(let r, let g, let b): values["rgb"] = [r, g, b]
        case .rgbw(let r, let g, let b, let w): values["rgbw"] = [r, g, b, w]
        case nil: break
        }
        return values
    }
}

/// One in-memory observation. Handles are random per snapshot and only resolve
/// through this instance. Never return the actual endpoint, role alias or source ID.
@MainActor struct MCPReadings {
    fileprivate let baseline: ProposalBaseline
    fileprivate let source: CameraSource
    fileprivate let session: UUID
    fileprivate let profile: EquipmentProfile
    private let obsSession: UUID
    private let obsRevision: UInt64
    private let obsReady: Bool
    private let targetsOBS: Bool
    private let demo: Bool
    private let connected: Bool
    private let cameraAllowed: Bool
    private let lockReason: String?
    fileprivate let settings: [String: CameraReadout]
    fileprivate let handles: [String]

    var changesLocked: Bool { lockReason != nil }
    var model: String {
        if source.id == "gphoto" { return "gPhoto (read-only)" }
        return CameraSource.sceneSources.first { $0 == source }?.rawValue ?? "Camera"
    }

    private static func lock(_ d: Director) -> String? {
        if d.uncertain { return "recording_unknown" }
        if d.isRecording { return "recording_or_streaming" }
        if d.lighting.profileFreshnessProblem != nil { return "profile_changed" }
        if d.busy != nil || d.editsLocked || d.takeSince != nil || d.camera.connecting ||
            !d.lighting.canEditProfiles || d.lighting.manualEditInProgress { return "busy" }
        return nil
    }

    init(_ d: Director) {
        baseline = d.proposalBaseline
        profile = d.lighting.activeProfile
        source = d.camera.source
        session = d.camera.sessionID
        demo = d.camera.demo
        connected = d.camera.isReady
        cameraAllowed = d.cameraAIEnabled && (try? d.checkProfileCamera()) != nil
        obsSession = d.obs.sessionID
        obsRevision = d.obs.streamRevision
        obsReady = d.obs.isReady
        targetsOBS = d.targetsOBS
        lockReason = Self.lock(d)
        handles = baseline.lights.endpoints.map { _ in UUID().uuidString }
        var rows: [String: CameraReadout] = [:]
        for key in Setting.allCases {
            if let row = d.camera.row(d.camera.usesTether ? key.tetherID : key.rawValue) {
                rows[key.rawValue] = row
            }
        }
        for key in ["compensation", "liveISO", "format", "lens"] { rows[key] = d.camera.row(key) }
        settings = rows
    }

    fileprivate func sameStudio(_ d: Director) -> Bool {
        session == d.camera.sessionID && source == d.camera.source && demo == d.camera.demo &&
        connected == d.camera.isReady && profile == d.lighting.activeProfile &&
        obsSession == d.obs.sessionID && obsRevision == d.obs.streamRevision && obsReady == d.obs.isReady &&
        targetsOBS == d.targetsOBS && baseline.grade == d.frames.grade && baseline.adjust == d.frames.adjust
    }

    func isCurrent(_ d: Director) -> Bool {
        sameStudio(d) && lockReason == Self.lock(d) && baseline.camera == d.camera.cameraSnapshot &&
        baseline.lights == d.lighting.aiBaseline && baseline.preview == d.frames.stamp?.source &&
        baseline.cameraAIEnabled == d.cameraAIEnabled
    }

    private func choices(_ key: String) -> [String] {
        guard !changesLocked, cameraAllowed, CameraSource.sceneSources.contains(source),
              let row = settings[key], Setting(rawValue: key) != nil || key == "compensation" else { return [] }
        return row.choices.filter { !$0.hasPrefix("Photo") && row.option($0) != nil }
    }

    private func reading(_ key: String) -> String? {
        guard let row = settings[key], !["—", "--", ""].contains(row.value) else { return nil }
        // gPhoto supplies arbitrary widget strings. Share only recognizable exposure
        // values, never the user-entered model, port or a free-form widget label.
        if source.id == "gphoto" {
            let pattern: String
            switch key {
            case "iso": pattern = #"^(Auto|[0-9]{1,7})$"#
            case "iris": pattern = #"^(f/)?[0-9]{1,3}(\.[0-9]{1,2})?$"#
            case "shutter": pattern = #"^[0-9]{1,4}([./][0-9]{1,6})? ?s?$"#
            case "wb": pattern = #"^(Auto|Manual|Daylight|Cloudy|Shade|Tungsten|Fluorescent|Flash|Kelvin|[0-9]{4,5} ?K)$"#
            default: return nil
            }
            guard row.value.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        }
        return row.value
    }

    func cameraSettings() -> AIJSON {
        let keys = Setting.allCases.map(\.rawValue) + ["compensation"] +
            ["liveISO", "format", "lens"].filter { settings[$0] != nil }
        let fields: [AIJSON] = keys.map { key in
            let choices = choices(key)
            var field: AIJSON = ["setting": key, "choices": choices, "locked": choices.isEmpty]
            field["value"] = reading(key)
            if choices.isEmpty {
                if !connected { field["reason"] = "disconnected" }
                else if settings[key] == nil { field["reason"] = "unsupported" }
                else if reading(key) == nil { field["reason"] = "unreadable" }
                else { field["reason"] = lockReason ?? (!cameraAllowed ? "permission_denied" : "read_only") }
            }
            return field
        }
        return ["model": model, "connected": connected, "settings": fields]
    }

    private func alias(_ endpoint: LightEndpoint) -> String? {
        baseline.lights.bindings.first { $0.value.endpoint == endpoint.id }?.key
    }

    func lights() -> AIJSON {
        let rows: [AIJSON] = baseline.lights.endpoints.enumerated().map { index, light in
            let role = alias(light)
            let allowed = role.flatMap { try? baseline.lights.endpoint(for: $0, automated: true) } == light
            var row = light.reading.publicValues
            row["handle"] = handles[index]
            if let role, StudioLighting.roles.contains(role) { row["role"] = role }
            row["state"] = light.blocked != nil ? "busy_or_unavailable" : light.reading.isEmpty ? "unknown" : "observed"
            row["locked"] = changesLocked || !allowed || light.blocked != nil || light.reading.power == false
            let c = light.capabilities
            if let range = c.intensity {
                row["brightnessRange"] = ["min": range.lowerBound, "max": range.upperBound, "step": c.intensityStep, "unit": "percent"] as AIJSON
            }
            if let range = c.kelvin {
                row["kelvinRange"] = ["min": range.lowerBound, "max": range.upperBound, "step": c.kelvinStep, "unit": "K"] as AIJSON
            }
            return row
        }
        let missing = StudioLighting.roles.filter { role in
            profile.bindings[role] != nil && (try? baseline.lights.endpoint(for: role)) == nil
        }
        return ["lights": rows, "unavailableRoles": missing]
    }

    func adjustments(_ args: AIJSON, director d: Director) throws -> MCPAdjustmentPlan {
        guard let camera = (args["camera"] ?? []) as? [AIJSON],
              let lights = (args["lights"] ?? []) as? [AIJSON],
              !camera.isEmpty || !lights.isEmpty else { throw MCPAdjustmentError.invalid }
        var values = [String: String]()
        for item in camera {
            guard item.count == 2, let key = item["setting"] as? String, let value = item["value"] as? String,
                  values.updateValue(value, forKey: key) == nil else { throw MCPAdjustmentError.invalid }
        }
        func integer(_ value: Any?) throws -> Int? {
            guard let value else { return nil }
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let n = Int(exactly: number) else { throw MCPAdjustmentError.invalid }
            return n
        }
        var requests = [SceneLight]()
        for item in lights {
            guard Set(item.keys).isSubset(of: ["handle", "brightness", "kelvin"]),
                  let handle = item["handle"] as? String, let index = handles.firstIndex(of: handle),
                  let role = alias(baseline.lights.endpoints[index]) else { throw MCPAdjustmentError.invalid }
            let change = try LightPatch(brightness: integer(item["brightness"]).map(Double.init),
                                        colour: integer(item["kelvin"]).map(LightColour.white))
            requests.append(.init(role: role, change: change))
        }
        return try plan(values, requests, director: d)
    }

    private struct Comparison {
        var differences: [AIJSON] = []
        var blockers: [String] = []
        var omissions: [String] = []
        var camera: [String: String] = [:]
        var lights: [SceneLight] = []
    }

    private func comparison(_ recipe: Recipe, _ d: Director) throws -> Comparison {
        guard isCurrent(d) else { throw MCPAdjustmentError.stale }
        var result = Comparison()
        if !recipe.camera.isEmpty {
            let sameModel = recipe.cameraProfile.map { $0 == source.id }
                ?? ((recipe.cameraName ?? CameraSource.sony.rawValue) == source.rawValue)
            if !sameModel || !connected { result.blockers.append("camera_mismatch") }
            // A malformed saved value could contain arbitrary local text. Only
            // disclose tokens recognized by the current camera.
            for key in recipe.camera.keys.sorted() {
                guard let wanted = recipe.camera[key], let field = settings[key],
                      Setting(rawValue: key) != nil || key == "compensation",
                      let before = reading(key) else { result.blockers.append("unavailable_camera_field"); continue }
                if wanted == before { continue }
                guard let value = d.camera.compatible(wanted, with: field),
                      !value.hasPrefix("Photo") else { result.blockers.append("unsupported_\(key)"); continue }
                guard before != value else { continue }
                result.differences.append(["setting": key, "current": before, "requested": value])
                result.camera[key] = value
                if !cameraAllowed { result.blockers.append("camera_permission") }
            }
        }
        for item in recipe.sceneLights {
            guard StudioLighting.roles.contains(item.role) else {
                result.blockers.append("unrecognized_role"); continue
            }
            guard let light = try? baseline.lights.endpoint(for: item.role) else {
                if item.required { result.blockers.append("missing_\(item.role)") }
                else { result.omissions.append("missing_\(item.role)") }
                continue
            }
            var patch = item.change
            let previous = patch.previousValues(in: light.reading)
            if previous == patch { continue }
            result.differences.append(["role": item.role, "current": previous.publicValues, "requested": patch.publicValues])
            if patch.power == previous.power { patch.power = nil }
            if patch.colour == previous.colour { patch.colour = nil }
            if patch.brightness == previous.brightness { patch.brightness = nil }
            guard Self.supported(patch, on: light) else {
                if item.required { result.blockers.append("unsupported_\(item.role)") }
                else { result.omissions.append("unsupported_\(item.role)") }
                continue
            }
            guard baseline.lights.bindings[item.role]?.allowsAI == true else {
                result.blockers.append("permission_\(item.role)"); continue
            }
            // Once reviewed, every included edit must be verified before continuing.
            result.lights.append(.init(role: item.role, change: patch))
        }
        if changesLocked { result.blockers.append("studio_locked") }
        return result
    }

    func compare(_ recipe: Recipe, director d: Director) throws -> AIJSON {
        let result = try comparison(recipe, d)
        return ["differences": result.differences, "blockers": result.blockers,
                "omissions": result.omissions, "scope": "camera_and_lights_only"]
    }

    func scene(_ recipe: Recipe, director d: Director) throws -> MCPAdjustmentPlan {
        let result = try comparison(recipe, d)
        guard result.blockers.isEmpty else { throw MCPAdjustmentError.blocked }
        let omitted = result.omissions.isEmpty ? [] : ["Skipped optional lights · " + result.omissions.joined(separator: ", ")]
        return try plan(result.camera, result.lights, director: d, notes: omitted)
    }

    private static func supported(_ patch: LightPatch, on light: LightEndpoint) -> Bool {
        guard patch.power == nil, light.reading.power != false,
              patch.brightness == nil || light.reading.brightness != nil,
              (try? light.validate(patch)) != nil else { return false }
        if let colour = patch.colour {
            guard case .white = colour, case .white = light.reading.colour else { return false }
        }
        return true
    }

    private func plan(_ requested: [String: String], _ requests: [SceneLight], director d: Director,
                      notes: [String] = []) throws -> MCPAdjustmentPlan {
        guard isCurrent(d) else { throw MCPAdjustmentError.stale }
        guard !changesLocked else { throw MCPAdjustmentError.busy }
        guard requested.isEmpty || cameraAllowed else { throw MCPAdjustmentError.denied }
        var camera = requested
        if camera["kelvin"] != nil {
            guard camera["wb"] == nil || camera["wb"] == "Kelvin" else { throw MCPAdjustmentError.invalid }
            if reading("wb") != "Kelvin" { camera["wb"] = "Kelvin" }
        }
        for (key, value) in camera {
            guard choices(key).contains(value), let row = settings[key], reading(key) != nil,
                  let option = row.option(value),
                  (try? baseline.camera.request(key: row.key, value: option.value))?.target == option
            else { throw MCPAdjustmentError.invalid }
            if value == row.value { camera[key] = nil }
        }
        var lines = [String]()
        let keys = Setting.allCases.map(\.rawValue) + ["compensation"]
        for key in keys {
            if let value = camera[key], let current = reading(key) {
                lines.append("\(model) · \(sceneSettingTitle(key)) · \(current) → \(value)")
            }
        }
        var lights = [SceneLight]()
        var roles = Set<String>()
        for item in requests {
            guard roles.insert(item.role).inserted,
                  let light = try? baseline.lights.endpoint(for: item.role) else { throw MCPAdjustmentError.invalid }
            guard baseline.lights.bindings[item.role]?.allowsAI == true else { throw MCPAdjustmentError.denied }
            var patch = item.change
            guard Self.supported(patch, on: light) else { throw MCPAdjustmentError.invalid }
            if patch.brightness == light.reading.brightness { patch.brightness = nil }
            if patch.colour == light.reading.colour { patch.colour = nil }
            if patch.isEmpty { continue }
            let name = d.lighting.name(for: light)
            let role = StudioLighting.roles.contains(item.role) ? item.role.capitalized : "Unassigned"
            lines.append("\(name) · \(role) · \(patch.previousValues(in: light.reading).summary) → \(patch.summary)")
            lights.append(.init(role: item.role, change: patch))
        }
        guard !lines.isEmpty else { throw MCPAdjustmentError.unchanged }
        let lampPlan: LightPlan?
        do {
            lampPlan = lights.isEmpty ? nil : try ScenePlanner.plan(lights, current: d.lighting.aiBaseline,
                                                                    automated: true, baseline: baseline.lights)
        } catch { throw MCPAdjustmentError.invalid }
        return .init(summary: (lines + notes).joined(separator: "\n"), observation: self, camera: camera,
                     lights: lights, lightPlan: lampPlan)
    }
}

/// The review contains only validated camera tokens and automated light plans.
/// Neither a recipe nor a client can pass a look, recording or OBS command here.
@MainActor struct MCPAdjustmentPlan {
    let summary: String
    fileprivate let observation: MCPReadings
    fileprivate let camera: [String: String]
    fileprivate let lights: [SceneLight]
    fileprivate let lightPlan: LightPlan?

    func apply(director d: Director, authorized: @escaping @MainActor () -> Bool) async -> AIJSON {
        guard authorized(), !Task.isCancelled else { return ["status": "permission_denied"] }
        guard d.busy == nil, !d.editsLocked, d.takeSince == nil, d.lighting.canEditProfiles,
              !d.lighting.manualEditInProgress else { return ["status": "busy"] }
        guard observation.isCurrent(d) else { return ["status": "stale_snapshot"] }
        let job = "Applying reviewed settings"
        let journal = SceneRecovery(d, name: "Before reviewed settings")
        let separate = lights.contains { !StudioLighting.roles.contains($0.role) }
        var dispatched: String?
        d.busy = job
        defer {
            // Unassigned aliases can only be resolved by StudioLighting's restore.
            if separate { journal.lights = nil }
            if journal.hasChanges { d.sceneRecovery = journal }
            if d.busy == job { d.busy = nil }
        }

        // Camera.busy includes our own transaction. Recheck all other locks at
        // dispatch, after the driver has drained preview and checked descriptors.
        @MainActor func permitted() -> Bool {
            guard authorized(), !Task.isCancelled, observation.sameStudio(d), d.busy == job,
                  !d.isRecording, !d.uncertain, d.countdown == nil, d.takeSince == nil,
                  !d.recorderBusy, !d.camera.switching, !d.obs.commandInFlight,
                  !d.lighting.manualEditInProgress, d.lighting.profileFreshnessProblem == nil else { return false }
            if !camera.isEmpty && (!d.cameraAIEnabled || (try? d.checkProfileCamera()) == nil) { return false }
            for key in camera.keys {
                guard let original = observation.settings[key], let current = d.camera.row(original.id),
                      current.value == (journal.confirmedCamera[key] ?? original.value) else { return false }
            }
            return true
        }
        do {
            try await d.execute(camera, plan: lightPlan, grade: d.frames.grade, adjust: d.frames.adjust,
                                includesGrade: false, tracking: journal, automated: true,
                                onCameraSend: { key in
                guard permitted(), self.observation.baseline.lights == d.lighting.aiBaseline,
                      let value = self.camera[key], let row = self.observation.settings[key],
                      d.camera.row(row.id)?.choices.contains(value) == true else { throw MCPAdjustmentError.stale }
                dispatched = key
            }, lightPermission: permitted, separateLightRestore: separate)
        } catch {
            // An error after dispatch cannot tell us whether the camera applied
            // the setting. Do not retry. Preserve every receipt already obtained.
            return outcome(journal, dispatched: dispatched, completed: false)
        }
        return outcome(journal, dispatched: dispatched, completed: true)
    }

    private func outcome(_ journal: SceneRecovery, dispatched: String?, completed: Bool) -> AIJSON {
        var confirmed = [AIJSON](), skipped = [AIJSON](), failed = [AIJSON](), uncertain = [AIJSON]()
        for key in camera.keys.sorted() {
            if let value = journal.confirmedCamera[key] { confirmed.append(["setting": key, "value": value]) }
            else if dispatched == key { uncertain.append(["setting": key]) }
            else { skipped.append(["setting": key]) }
        }
        for item in lights {
            let base = observation.baseline.lights
            guard let id = base.bindings[item.role]?.endpoint,
                  let index = base.endpoints.firstIndex(where: { $0.id == id }) else { continue }
            let fields = item.change.publicValues.keys.sorted()
            var row: AIJSON = ["handle": observation.handles[index], "fields": fields]
            guard let receipt = journal.lights?.results.first(where: { $0.request.role == item.role })?.receipt else {
                skipped.append(row)
                continue
            }
            row["observed"] = receipt.observed?.reading.publicValues
            switch receipt.outcome {
            case .confirmed: confirmed.append(row)
            case .failed, .rejected: failed.append(row)
            case .skipped: skipped.append(row)
            case .unknown, .acknowledged: uncertain.append(row)
            }
        }
        let status: String
        if !uncertain.isEmpty { status = "outcome_unknown" }
        else if completed && skipped.isEmpty && failed.isEmpty { status = "applied" }
        else if !confirmed.isEmpty { status = "partial" }
        else { status = failed.isEmpty ? "stale_snapshot" : "failed" }
        return ["status": status, "confirmed": confirmed, "skipped": skipped, "failed": failed, "uncertain": uncertain]
    }
}
