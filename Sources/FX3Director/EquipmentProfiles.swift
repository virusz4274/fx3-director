import Foundation
import StudioCore

extension UserDefaults {
    /// A second window or process may have updated this collection since it
    /// was loaded. Reject changed, removed and unreadable values before saving.
    func lightingMatches<Value: Decodable & Equatable>(_ key: String, expected: Value?, missing: Value? = nil) -> Bool {
        guard let raw = object(forKey: key) else { return expected == missing }
        guard let data = raw as? Data, let expected else { return false }
        return (try? JSONDecoder().decode(Value.self, from: data)) == expected
    }
}

/// Only local preferences carry hardware identities. A portable scene has role names and settings.
struct EquipmentProfile: Identifiable, Codable, Equatable {
    struct CameraPin: Codable, Equatable {
        var sourceID: String
        var identity: String?
    }

    let id: UUID
    var name: String
    var camera: CameraPin?
    var bindings: [String: LightBinding]
    // Optional for compatibility with existing profiles. Bound lights keep
    // their original, explicit permission even when it was set to off.
    var excludedCameras: Set<String>?
    var excludedUnassignedLights: Set<EndpointID>?

    func allowsAI(for id: EndpointID) -> Bool {
        if let match = bindings.values.first(where: { $0.endpoint == id }) { return match.allowsAI }
        return excludedUnassignedLights?.contains(id) != true
    }

    mutating func replaceBindings(_ updated: [String: LightBinding]) {
        var excluded = excludedUnassignedLights ?? []
        for old in bindings.values where !old.allowsAI { excluded.insert(old.endpoint) }
        excluded.subtract(updated.values.map(\.endpoint))
        excludedUnassignedLights = excluded.isEmpty ? nil : excluded
        bindings = updated
    }

    var cameraSourceID: String? { camera?.sourceID }
    var cameraIdentity: String? { camera?.identity }
}

enum EquipmentChange {
    case create(String, camera: EquipmentProfile.CameraPin?)
    case duplicate(String)
    case rename(String)
    case camera(EquipmentProfile.CameraPin?)
    case select(UUID)
    case delete(UUID)
}

/// Storing the selection and bindings together avoids applying another room's
/// assignments on restart. There is always one active profile, even on first run.
struct EquipmentProfiles: Codable, Equatable {
    static let key = "StudioLighting.profiles.v1"
    static let legacyKey = "StudioLighting.roles.v1"
    static let changedMessage = "Equipment profiles changed elsewhere. Reopen the app to load the latest assignments."
    var active = EquipmentProfile(id: UUID(), name: "My studio", bindings: [:])
    private var others: [EquipmentProfile] = []
    var all: [EquipmentProfile] {
        ([active] + others).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    @MainActor static func load(_ defaults: UserDefaults?) throws -> Self {
        guard let defaults else { return Self() }
        if defaults.object(forKey: key) != nil {
            guard let data = defaults.data(forKey: key) else { throw LightingError("Invalid equipment profiles.") }
            let stored = try JSONDecoder().decode(Self.self, from: data)
            try stored.validate()
            return stored
        }
        var initial = Self()
        if defaults.object(forKey: legacyKey) != nil {
            guard let data = defaults.data(forKey: legacyKey) else { throw LightingError("Invalid light roles.") }
            let saved = try JSONDecoder().decode([String: LightBinding].self, from: data)
            initial.active.bindings = saved.filter { StudioLighting.roles.contains($0.key) }
        }
        try initial.save(defaults, replacing: nil)
        return initial
    }

    @MainActor func save(_ defaults: UserDefaults?, replacing previous: Self?) throws {
        try validate()
        guard let defaults else { return }
        let data = try JSONEncoder().encode(self)
        guard defaults.lightingMatches(Self.key, expected: previous) else {
            throw LightingError(Self.changedMessage)
        }
        defaults.set(data, forKey: Self.key)
        guard defaults.data(forKey: Self.key) == data else {
            throw LightingError("Couldn’t verify the saved equipment profiles. Reopen the app to check the assignments.")
        }
    }

    @MainActor private func validate() throws {
        var ids = Set<UUID>(), names = Set<String>()
        for profile in [active] + others {
            let name = profile.name
            guard !name.isEmpty, name.count <= 80, !name.contains(where: \.isNewline) else {
                throw LightingError("Enter a profile name on one line, up to 80 characters.")
            }
            guard names.insert(name.lowercased()).inserted else { throw LightingError("Choose a different profile name.") }
            guard ids.insert(profile.id).inserted, profile.cameraSourceID != "", profile.cameraIdentity != "",
                  profile.bindings.keys.allSatisfy(StudioLighting.roles.contains),
                  Set(profile.bindings.values.map(\.endpoint)).count == profile.bindings.count else {
                throw LightingError("Invalid equipment assignments.")
            }
        }
    }

    mutating func change(_ edit: EquipmentChange) throws {
        func clean(_ name: String) -> String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
        switch edit {
        case .duplicate(let name): try change(.create(name, camera: active.camera))
        case .create(let name, let camera):
            others.append(active)
            active = EquipmentProfile(id: UUID(), name: clean(name), camera: camera, bindings: active.bindings,
                                      excludedCameras: active.excludedCameras,
                                      excludedUnassignedLights: active.excludedUnassignedLights)
        case .rename(let name): active.name = clean(name)
        case .camera(let pin): active.camera = pin
        case .select(let id):
            if id == active.id { return }
            guard let i = others.firstIndex(where: { $0.id == id }) else { throw LightingError("Profile unavailable.") }
            swap(&active, &others[i])
        case .delete(let id):
            guard let i = others.firstIndex(where: { $0.id == id }) else {
                throw LightingError("Select another profile before deleting this one.")
            }
            others.remove(at: i)
        }
    }
}
