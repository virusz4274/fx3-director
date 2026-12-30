import SwiftUI

/// Everything needed to bring a look back: camera, light, colour, and what the room should be doing.
struct Recipe: Codable, Equatable {
    var name: String, about: String, room: String
    var camera: [String: String]
    var brightness: Double, kelvin: Int, hue = 0, saturation = 0
    var grade: Grade
    /// Colour correction on top of the look. Missing in older saved sets.
    var adjust: Adjust? = nil
    var cameraName: String? = nil

    /// Preserve the original Sony recipes. Translate only exact supported
    /// values and keep camera-specific profiles on the matching body.
    @MainActor func forCamera(_ device: Camera) -> [String: String] {
        if !device.isFuji {
            guard cameraName == CameraSource.fuji.rawValue else { return camera }
            return camera.filter { key, value in
                guard let setting = Setting(rawValue: key), setting != .mode, setting != .profile else { return false }
                return device.options(setting).contains(value)
            }
        }
        var compatible: [String:String] = [:]
        for key in Setting.allCases {
            guard let value = camera[key.rawValue], let field = device.row(key.tetherID) else { continue }
            if let match = device.compatible(value, with: field) { compatible[key.rawValue] = match }
            if key == .kelvin && (camera["wb"] == nil || camera["wb"] == "Kelvin") {
                if device.options(.wb).contains("Kelvin") { compatible["wb"] = "Kelvin" }
                if device.value(.wb) != "Kelvin" { compatible["kelvin"] = value }
            }
        }
        if let value = camera["compensation"], device.row("compensation")?.choices.contains(value) == true {
            compatible["compensation"] = value
        }
        return compatible
    }

    static let lamps = "Curtains closed, ceiling light off, both lamps behind the person on. Amaran to one side of the face, just above eye level, and softened: through a softbox or diffuser, or turned to bounce off a pale wall."
    private static func cam(_ k: Int, _ iso: Int) -> [String: String] { ["profile": "PP11", "kelvin": "\(k)K", "iris": "f/2.8", "shutter": "1/50", "iso": "\(iso)", "focus": "AF-C"] }
    private static let picked = lamps + " Aim it at the face, not the chest. A dark jacket or dark top suits this look."
    static let night: [Recipe] = [
        .init(name: "Warm lounge", about: "Cosy golden lamps. Rants, podcasts, late-night talks.", room: picked, camera: cam(3500, 250), brightness: 26, kelvin: 3600, grade: .film),
        .init(name: "Clean studio", about: "Neutral and trustworthy. Sales calls.", room: picked, camera: cam(3000, 250), brightness: 29, kelvin: 3100, grade: .natural),
        .init(name: "Lounge at night, brighter", about: "Relaxed evening warmth, open and clear. Friendly talks and client stories.", room: picked, camera: cam(4100, 320), brightness: 28, kelvin: 3500, grade: .film),
        .init(name: "Golden hour, brighter", about: "Sunset indoors, earlier in the evening. Wins, gratitude, motivation.", room: picked, camera: cam(4600, 320), brightness: 29, kelvin: 5600, hue: 32, saturation: 60, grade: .film),
        .init(name: "Warm workshop", about: "A maker in their own space. Rants and everyday videos.",
              room: "Ceiling light off, both lamps on, one of them close behind the person so it glows in the picture. Amaran to one side of the face, a little above eye level, softened, aimed at the face and not at the chest. Shelves, plants and objects close behind the person look good here. Person sits facing the camera, leaning in slightly, hands together.",
              camera: cam(3500, 200), brightness: 28, kelvin: 3800, grade: .earth),
        .init(name: "Lounge at night", about: "Relaxed evening conversation. Friendly talks and client stories.",
              room: "Ceiling light off, both lamps on. A lounge chair looks better than an office or gaming chair. Amaran to one side of the face, a little above eye level, softened, aimed at the face and not at the chest. Camera far enough back to show the arms of the chair. Cream, brown or dark clothes suit it.",
              camera: cam(4100, 200), brightness: 26, kelvin: 3500, grade: .film),
        .init(name: "Old cabin", about: "Dark, brown and quiet. Life stories.",
              room: "Ceiling light off, only one or two lamps on and dim. Amaran far round to one side at face height, softened, aimed at the face, so most of the far side is in shadow. The person turns towards the light and looks past the camera, not into it. A brown or wooden chair looks better than an office or gaming chair. Nothing white or modern in the picture. Dark or earthy clothes suit it.",
              camera: cam(3600, 125), brightness: 26, kelvin: 3400, grade: .cabin),
        .init(name: "Old film", about: "Dim amber living room, like a 1970s film. Stories and honest talks.",
              room: "Ceiling light off, only the two lamps behind the person on. The person sits turned slightly away from the camera. A lounge chair looks better than an office or gaming chair. Amaran well to one side at face height, softened or bounced off a wall, so the far side of the face falls into shadow. Anything white, modern or bright out of the frame. Dark or earthy clothes suit it.",
              camera: cam(3500, 200), brightness: 18, kelvin: 3000, grade: .amber),
        .init(name: "Midnight", about: "Dark and serious. Storytelling and live streams.", room: lamps, camera: cam(3200, 160), brightness: 30, kelvin: 3400, grade: .night),
        .init(name: "Cool contrast", about: "Crisp face against warm lamps. Punchy reels.", room: lamps, camera: cam(3600, 200), brightness: 32, kelvin: 4600, grade: .teal),
        .init(name: "Moonlight", about: "Cool face, warm lamps. Late-night stories and confessions.", room: "Curtains closed, ceiling light off, both lamps behind the person on. Amaran to one side and a little above the face, like light from a window. Face turned slightly towards it.", camera: cam(3800, 250), brightness: 17, kelvin: 5600, hue: 215, saturation: 24, grade: .night),
        .init(name: "Teal night", about: "The blockbuster look: teal against orange. Reels and hooks.", room: "Curtains closed, ceiling light off, both lamps behind the person on: they are the orange half of the look. Amaran moved round to one side of the face, a little above eye level and softened, so the far side of the face falls into shadow. Anything white out of the frame. Dark plain clothes are best, because a pale shirt soaks up the teal. Person in the middle or a third of the way across, not hidden by the chair.", camera: cam(3900, 200), brightness: 18, kelvin: 5600, hue: 187, saturation: 15, grade: .teal),
        .init(name: "Red room", about: "Danger and anger. Short, intense rants.", room: "Curtains closed, ceiling light off, both lamps behind the person on. Amaran to one side at face height, so half the face stays dark.", camera: cam(3800, 320), brightness: 38, kelvin: 5600, hue: 4, saturation: 78, grade: .night),
        .init(name: "Firelight", about: "Like sitting by a fire. Life lessons and quiet talks.", room: "Curtains closed, ceiling light off, both lamps behind the person on. Amaran low, below face height, to one side.", camera: cam(4000, 250), brightness: 14, kelvin: 5600, hue: 26, saturation: 62, grade: .film),
        .init(name: "Lamps only", about: "Mostly shadow, lit by the lamps. Mysterious openings.", room: "Curtains closed, ceiling light off, both lamps behind the person on. Amaran far back or bounced off the wall. A lamp moved closer to one side of the face helps.", camera: cam(3500, 400), brightness: 3, kelvin: 3000, hue: 0, saturation: 0, grade: .night),
        .init(name: "Documentary", about: "Honest interview look. Serious talks and client stories.", room: "Curtains closed, ceiling light off, both lamps behind the person on. Amaran well to one side, softened. The person looks just past the camera, not into it.", camera: cam(3700, 200), brightness: 20, kelvin: 4000, hue: 0, saturation: 0, grade: .natural),
        .init(name: "Golden hour", about: "Sunset indoors. Wins, gratitude, motivation.", room: "Curtains closed, ceiling light off, both lamps behind the person on. Amaran to one side at face height, like a low sun.", camera: cam(4600, 200), brightness: 26, kelvin: 5600, hue: 32, saturation: 60, grade: .film),
        .init(name: "Thriller green", about: "Uneasy and gritty. Exposing scams, telling hard truths.", room: "Curtains closed, ceiling light off, both lamps behind the person on. Amaran high and to one side, like a tired office light.", camera: cam(3600, 200), brightness: 15, kelvin: 5600, hue: 80, saturation: 16, grade: .amber),
        .init(name: "Neon pink", about: "Night-club energy. Bold reels and trailers.", room: "Curtains closed, ceiling light off, both lamps behind the person on. Amaran to one side or behind the shoulder, like a neon sign out of the picture.", camera: cam(3700, 320), brightness: 30, kelvin: 5600, hue: 335, saturation: 48, grade: .night),
        .init(name: "Natural warm", about: "Natural skin in a warm, bright room. Everyday videos.",
              room: "Ceiling light off, both lamps on. Amaran to one side of the face, a little above eye level, softened, aimed at the face and not at the chest. Dark clothes suit it.",
              camera: cam(3900, 400), brightness: 18, kelvin: 3000, grade: .natural),
    ]
    private static let windowOpen = "The curtain stays open on purpose and the window behind the person is part of the look, so never ask to close it completely. No direct sun on the person. Ceiling light off. The Amaran runs strong here to balance the window: to one side of the face, a little above eye level, softened, aimed at the face. Never raise the ISO above 250, because that turns the window white."
    static let day: [Recipe] = [
        .init(name: "Clean morning", about: "Curtain open, window in view, clear natural face. Calls, rants, serious talks.",
              room: "The curtain stays open on purpose: the window behind the person is part of the look, so never ask to close it, even though the window is the brightest thing in the picture. No direct sun on the person. Lamps and ceiling light off. The Amaran runs very strong here to balance the window: to one side of the face, a little above eye level, softened, aimed at the face, and further to the side if the forehead shines. Never raise the ISO above 200, because that turns the window white; keep the face a little darker and richer instead.",
              camera: ["profile": "PP11", "kelvin": "6300K", "iris": "f/4", "shutter": "1/50", "iso": "125", "focus": "AF-C"], brightness: 85, kelvin: 6000, grade: .natural),
        // The next three were matched to reference pictures with the colour correction.
        .init(name: "Soft home", about: "Warm, gentle and homely. Everyday videos and friendly talks.",
              room: windowOpen + " Both lamps on, for a warm glow. Plants and wood close behind the person suit it, and so do soft blue, grey or light clothes: the look keeps blue true while the rest is warm.",
              camera: ["profile": "PP11", "kelvin": "5500K", "iris": "f/2.8", "shutter": "1/50", "iso": "125", "focus": "AF-C"], brightness: 50, kelvin: 4900, grade: .natural,
              adjust: Adjust(brightness: -3, contrast: 6, warmth: 20, tint: -3, shadowWarmth: 16, fade: 6, morning: 60, lamps: 77, blues: 58)),
        .init(name: "Dark study", about: "Dark, brown and quiet by daylight. Stories and serious talks.",
              room: windowOpen + " The room is meant to be dark and brown: do not brighten it. One lamp on behind the person is enough. If the curtain can cover part of the window, half closed is even better. Dark or earthy clothes suit it.",
              camera: ["profile": "PP11", "kelvin": "6000K", "iris": "f/5.6", "shutter": "1/50", "iso": "160", "focus": "AF-C"], brightness: 85, kelvin: 5200, grade: .natural,
              adjust: Adjust(brightness: -22, contrast: -20, shadows: -5, highlights: -30, warmth: 22, tint: -11, colour: 4, shadowWarmth: 2, blues: 15)),
        .init(name: "Crisp office", about: "Sharp and modern, like a studio in the city. Work videos, tutorials, reels.",
              room: windowOpen + " A lamp on in the background. The person turned a little towards their screen, as if working. The Amaran well to one side, so the far side of the face is darker.",
              camera: ["profile": "PP11", "kelvin": "5900K", "iris": "f/4", "shutter": "1/50", "iso": "160", "focus": "AF-C"], brightness: 78, kelvin: 5200, grade: .natural,
              adjust: Adjust(contrast: 30, shadows: 12, highlights: -15, warmth: -10, tint: -22, colour: 8, shadowWarmth: -35, fade: 2, lamps: 20, blues: 35)),
        .init(name: "Fresh daylight", about: "Bright, airy, honest. Sales calls and tutorials.", room: "Curtains open so daylight comes in, sun not directly on the person, lamps and ceiling light off. Amaran on the darker side of the face.", camera: cam(5600, 250), brightness: 28, kelvin: 5600, grade: .natural),
        .init(name: "Soft day", about: "Daylight kept out, lamps on. Cinematic at any hour.", room: lamps, camera: cam(4000, 250), brightness: 26, kelvin: 4100, grade: .film)
    ]
    static var all: [Recipe] { night + day }
    /// Saved next to the recordings, so they are easy to find and share.
    var picture: URL { Grade.folder.appendingPathComponent("\(name).jpg") }
}

/// One of the one-click sets. Which recipe each holds can be changed.
enum Slot: String, CaseIterable, Identifiable {
    case day1 = "Day 1", day2 = "Day 2", day3 = "Day 3", day4 = "Day 4", night1 = "Night 1", night2 = "Night 2", night3 = "Night 3", night4 = "Night 4"
    var id: String { rawValue }
    var title: String { "Set " + rawValue.suffix(1) }
    var isDay: Bool { rawValue.hasPrefix("Day") }
    static func isDay(_ d: Date) -> Bool { (7..<18).contains(Calendar.current.component(.hour, from: d)) }
}

@MainActor final class Sets: ObservableObject {
    @Published private(set) var recipes: [String: Recipe] = [:]
    /// Bumped when a reference picture is saved, so the cards reload it.
    @Published var pictures = 0
    @Published var day = Slot.isDay(Date())
    private let store: URL
    init() {
        store = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("FX3 Director/sets.json")
        guard !CommandLine.arguments.contains("--selftest") else { return }
        if let d = try? Data(contentsOf: store), let r = try? JSONDecoder().decode([String: Recipe].self, from: d) { recipes = r }
    }
    subscript(_ s: Slot) -> Recipe {
        get {
            if let r = recipes[s.rawValue] { return Recipe.all.first { $0.name == r.name } ?? r }
            switch s { case .day1: return Recipe.day[0]; case .day2: return Recipe.day[1]; case .day3: return Recipe.day[2]; case .day4: return Recipe.day[3]; case .night1: return Recipe.night[0]; case .night2: return Recipe.night[1]; case .night3: return Recipe.night[2]; case .night4: return Recipe.night[3] }
        }
        set {
            recipes[s.rawValue] = newValue
            if let d = try? JSONEncoder().encode(recipes) { try? d.write(to: store, options: .atomic) }
        }
    }
    func savePicture(_ i: CGImage, for r: Recipe) {
        try? FileManager.default.createDirectory(at: Grade.folder, withIntermediateDirectories: true)
        try? Claude.jpeg(i, width: 1920)?.write(to: r.picture); pictures += 1
    }
}

struct SetsRow: View {
    @ObservedObject var d: Director
    @ObservedObject var sets: Sets
    @ObservedObject var obs: OBS
    @ObservedObject var camera: Camera
    private var locked: Bool { d.busy != nil || d.isRecording || camera.busy || !camera.isReady }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Time of day", selection: $sets.day) { Text("Day call").tag(true); Text("Night video").tag(false) }.pickerStyle(.segmented).labelsHidden()
            let slots = Slot.allCases.filter { $0.isDay == sets.day }
            ForEach(Array(stride(from: 0, to: slots.count, by: 2)), id: \.self) { i in
                HStack(alignment: .top, spacing: 10) { ForEach(slots[i..<min(i + 2, slots.count)]) { card($0, short: slots.count > 2) } }
            }
        }
    }
    private func card(_ s: Slot, short: Bool) -> some View {
        let r = sets[s]
        return VStack(alignment: .leading, spacing: 4) {
            Button { d.use(s) } label: {
                Color.black.frame(maxWidth: .infinity).frame(height: short ? 68 : 93)
                    .overlay {
                        if sets.pictures >= 0, let i = NSImage(contentsOf: r.picture) { Image(nsImage: i).resizable().aspectRatio(contentMode: .fill) }
                        else { Text("Picture saved on first use").font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(6) }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 7)).contentShape(Rectangle())
            }.buttonStyle(.plain).help(r.about).accessibilityLabel("Use \(s.rawValue), \(r.name)").disabled(locked)
            HStack(spacing: 4) {
                VStack(alignment: .leading, spacing: 0) { Text(s.title).font(.callout).fontWeight(.medium); Text(r.name).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                Spacer(minLength: 0)
                Menu {
                    Section("Look for \(s.rawValue)") { ForEach(s.isDay ? Recipe.day : Recipe.night, id: \.name) { o in Button("\(o.name): \(o.about)") { sets[s] = o } } }
                    Divider()
                    Button("Save what I have now as \(s.rawValue)") { d.save(to: s) }.disabled(locked)
                } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("Change \(s.rawValue)")
            }
        }.frame(maxWidth: .infinity)
    }
}
