import AVFoundation

/// Private user configuration. Versionless files retain the original hints.
/// A missing pinned input must not silently select a different device.
struct Rig: Decodable {
    var captureCard = "", microphone = "", light = ""
    var captureID: String?, microphoneID: String?
    var gphotoModel: String?, gphotoPort: String?
    var valid = true
    private enum Key: String, CodingKey {
        case version, captureCard, microphone, light, captureID, microphoneID, gphotoModel, gphotoPort
    }
    init() {}
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Key.self)
        guard try (c.decodeIfPresent(Int.self, forKey: .version) ?? 1) == 1 else {
            throw CameraError("This rig.json version is unsupported.")
        }
        func read(_ key: Key) throws -> String? {
            let value = try c.decodeIfPresent(String.self, forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return value == "" ? nil : value
        }
        captureCard = try read(.captureCard) ?? ""
        microphone = try read(.microphone) ?? ""
        light = try read(.light) ?? ""
        captureID = try read(.captureID)
        microphoneID = try read(.microphoneID)
        gphotoModel = try read(.gphotoModel)
        gphotoPort = try read(.gphotoPort)
    }

    static let mine: Rig = {
        let f = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("FX3 Director/rig.json")
        guard FileManager.default.fileExists(atPath: f.path) else { return Rig() }
        do { return try JSONDecoder().decode(Rig.self, from: Data(contentsOf: f)) }
        catch {
            var rig = Rig()
            rig.valid = false
            return rig
        }
    }()

    var lightText: String {
        light.isEmpty
            ? "Infer the position and softness of the light from the picture. Ask once if necessary."
            : "Where the light is now: \(light) Ask at most once for it to be moved. If the pictures show it was moved, go by the pictures."
    }

    /// Match an opaque platform ID first. Resolve old names only when unique.
    static func select<T>(_ devices: [T], pinned: String?, id: (T) -> String, matches: (T) -> Bool) -> T? {
        let options = devices.filter { item in pinned.map { id(item) == $0 } ?? matches(item) }
        return options.count == 1 ? options.first : nil
    }

    func fitsMicrophone(_ name: String) -> Bool { !microphone.isEmpty && name.localizedCaseInsensitiveContains(microphone) }
    func fitsCard(_ name: String) -> Bool {
        if !captureCard.isEmpty { return name.localizedCaseInsensitiveContains(captureCard) }
        return !["virtual", "iphone", "ipad", "desk view"].contains { name.localizedCaseInsensitiveContains($0) }
    }
    var card: AVCaptureDevice? {
        guard valid else { return nil }
        let all = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified).devices
        return Self.select(all, pinned: captureID, id: \.uniqueID) { fitsCard($0.localizedName) }
    }

    var audioInput: AVCaptureDevice? {
        guard valid else { return nil }
        let all = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
        if microphoneID == nil && microphone.isEmpty {
            guard let input = AVCaptureDevice.default(for: .audio), !input.localizedName.localizedCaseInsensitiveContains("AirPods") else { return nil }
            return input
        }
        return Self.select(all, pinned: microphoneID, id: \.uniqueID) { fitsMicrophone($0.localizedName) }
    }
}
