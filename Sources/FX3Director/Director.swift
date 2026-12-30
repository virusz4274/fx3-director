import AppKit
import AVFoundation

struct Shot: Codable, Identifiable, Equatable {
    var id = UUID()
    var title: String, line: String, framing: String, light: String, seconds: Int
    var takes = 0, good = false
    enum CodingKeys: String, CodingKey { case title, line, framing, light, seconds, takes, good }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        title = try c.decode(String.self, forKey: .title); line = try c.decode(String.self, forKey: .line)
        framing = try c.decode(String.self, forKey: .framing); light = try c.decode(String.self, forKey: .light)
        seconds = try c.decode(Int.self, forKey: .seconds)
        takes = try c.decodeIfPresent(Int.self, forKey: .takes) ?? 0; good = try c.decodeIfPresent(Bool.self, forKey: .good) ?? false
    }
    /// Long enough to actually say the line at a relaxed pace.
    var duration: Double { max(Double(seconds), Double(line.split(separator: " ").count) / 2.3, 3) }
}
struct Script: Codable { var title: String; var look: String; var shots: [Shot] }
struct Look: Decodable {
    struct Change: Decodable { var setting: Setting; var value: String; var why: String }
    struct LightChange: Decodable { var light: String; var on: Bool; var brightness: Double; var kelvin: Int; var hue: Int; var saturation: Int; var why: String }
    var note: String, ready: Bool, grade: String, changes: [Change], lights: [LightChange], physical: [String]
}
struct Step: Decodable { var say: String, task: String, ready: Bool, grade: String, changes: [Look.Change], lights: [Look.LightChange] }
struct Review: Decodable { var keep: Bool; var note: String; var fixes: [String] }
struct Note: Identifiable { enum Kind { case director, you, change, problem }; let id = UUID(); var kind: Kind; var text: String }

@MainActor final class Director: ObservableObject {
    @Published var brief = ""
    @Published var script: Script? { didSet { save() } }
    @Published var shotIndex = 0
    @Published var notes: [Note] = []
    @Published var busy: String?
    @Published var countdown: Int?
    @Published var speak = true
    @Published var model = "claude-opus-5-6"
    @Published var effort = "medium"

    let camera: Camera, frames: FrameStore, amaran: Amaran, obs = OBS(), sets = Sets(), cleaner = CleanQueue()
    /// When the current take began, for the prompter. OBS keeps rolling between takes.
    @Published var takeSince: Date?
    /// Off means no picture is ever sent unless the person asks for something.
    @Published var watchLight = UserDefaults.standard.object(forKey: "watchLight") as? Bool ?? true { didSet { if persists { UserDefaults.standard.set(watchLight, forKey: "watchLight") } } }
    private var reference: FrameStats?, drift = 0, lastAdvice = Date.distantPast
    var isRecording: Bool { camera.recording || obs.active }
    private var gradeKey: String { camera.isFuji ? "grade.fujifilm" : "grade" }
    private var adjustKey: String { camera.isFuji ? "adjust.fujifilm" : "adjust" }

    private func loadColour() {
        let defaults = UserDefaults.standard
        frames.grade = Grade(rawValue: defaults.string(forKey: gradeKey) ?? "") ?? .off
        frames.adjust = defaults.data(forKey: adjustKey).flatMap { try? JSONDecoder().decode(Adjust.self, from: $0) } ?? .none
    }

    @Published var fujiRecordsInOBS = false
    var targetsOBS: Bool { camera.isFuji ? fujiRecordsInOBS : obs.isReady }
    var recordsInOBS: Bool { targetsOBS && obs.isReady }
    var canStartTake: Bool {
        guard !camera.recording else { return false }
        return targetsOBS ? obs.isReady : (camera.canRecord && !obs.active)
    }

    func select(_ source: CameraSource, hdmi: HDMI, demo: Bool = false, connect: Bool = true) {
        guard busy == nil, !camera.busy, !isRecording else { return }
        hdmi.stop()
        sending?.cancel()
        reference = nil
        drift = 0
        fujiRecordsInOBS = false
        start("Selecting camera") { [self] in
            let previous = camera.source
            await camera.select(source, demo: demo, connect: connect)
            if previous != camera.source { loadColour() }
            if obs.isReady { try await obs.use(frames.grade, frames.adjust, colour: frames.colour) }
        }
    }
    private var task: Task<Void, Never>?
    private var jobRecording: Date?
    private let voice = Voice()
    let listener = Listener()
    /// Wait for initial USB discovery before restoring the Sony startup preference.
    @Published var listening = false {
        didSet {
            if persists { UserDefaults.standard.set(listening, forKey: "listening") }
            if listening { Task { await listener.open() } } else { listener.close() }
        }
    }
    private var thinking: Task<Step, Error>?, later: String?, followUntil = Date.distantPast
    /// What the person has been asked to do, shown large on the picture.
    @Published var ask: String?
    @Published var directing = false
    private var reply: String?
    private var file: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("FX3 Director")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appendingPathComponent("script.json")
    }

    init(camera: Camera, frames: FrameStore, amaran: Amaran? = nil) {
        self.camera = camera; self.frames = frames; self.amaran = amaran ?? Amaran()
        listener.onHeard = { [weak self] t in self?.heard(t) }
        listener.onProblem = { [weak self] t in self?.say(.problem, t) }
        // Two words, so a cough doesn't cut the director off.
        listener.onPartial = { [weak self] t in
            guard let self, voice.isSpeaking, t.split(separator: " ").count >= 2, directing || Self.called(t) != nil || Date() < followUntil else { return }
            voice.stop()
        }
        listener.deaf = { [weak self] in
            guard let self else { return true }
            // Through a speaker, the microphone hears the director too. In headphones it doesn't, so they can talk over each other.
            return isRecording || camera.tether.transition != nil || takeSince != nil ||
                countdown != nil || (voice.isSpeaking && !Voice.onHeadphones)
        }
        cleaner.busyRecording = { [weak self] in self?.isRecording ?? false }
        cleaner.report = { [weak self] ok, t in self?.say(ok ? .change : .problem, t) }
        obs.onLost = { [weak self] t in self?.say(.problem, t) }
        if CommandLine.arguments.contains("--selftest") { persists = false; return }
        loadColour()
        if CommandLine.arguments.contains("--demo") { persists = false }
        else if let d = try? Data(contentsOf: file) { script = try? JSONDecoder().decode(Script.self, from: d) }
    }
    var persists = true
    private func save() { if persists, let s = script, let d = try? JSONEncoder().encode(s) { try? d.write(to: file) } }

    var shot: Shot? { script.flatMap { $0.shots.indices.contains(shotIndex) ? $0.shots[shotIndex] : nil } }

    // MARK: Prompts

    var cameraPrompt: String {
        if camera.isFuji {
            return """
            The camera is a Fujifilm X-S20 in movie mode. The profile field is film simulation.
            Only change available settings using the exact names and units shown. Keep the film simulation unless asked.
            Select Kelvin white balance before changing temperature. USB preview pauses during camera recording.
            Never infer recording status, clip quality or critical focus from a preview.
            """
        }
        return """
    The camera is a Sony FX3: full frame, no built-in ND filter, clean at high ISO.

    Profiles on this body, unless the user has changed them: PP11 is S-Cinetone, which looks finished in camera. PP8 and PP9 are S-Log3, \
    which looks flat and grey in the live picture, needs grading later, and wants about 1.5 stops over a normal meter reading. Prefer S-Cinetone unless \
    the user asks to grade. If PP8 and PP9 are not in the allowed list, S-Log3 is switched on in the \
    camera's own Log Shooting menu instead, so ask the person to do that if they want to grade. Off means the camera's standard look. Do not mistake a log picture for bad contrast. Clean base ISOs are 100 and 2000 in S-Cinetone, 800 and 12800 in S-Log3.
    """
    }

    var system: String { """
    You are the director and cinematographer on a small shoot, working with one person who is often alone and on camera. \
    \(Rig.mine.lightText)
    \(cameraPrompt)

    How you judge a picture: the face first. Skin should be natural and gently exposed, only a little brighter than the background, with shape from \
    one side. Then separation, then colour, then framing. Cinematic means soft directional light, controlled contrast, shallow but \
    usable depth, and motion blur from a shutter near double the frame rate (1/50 for 24 or 25p, 1/60 for 30p). Hold the shutter there and \
    get exposure from iris, ISO and light. In bright daylight, ask for an ND filter before you raise the shutter. Around f/2.8 is a safe start for one person who moves.

    When you control lights, build the look with light first and the camera second. You can't see where a light stands, so read its direction from \
    the picture. Keep the light on a face white or near white; strong colour belongs on a background or a clear creative request. Never raise a light aimed at a person \
    above 35% at night or 50% in daylight unless asked; if a face still looks dark, raise the ISO instead. Expect light and camera changes to land together, and allow for both when you choose exposure.

    Check for harsh light every time, and be strict. Signs: a shiny hot patch on the forehead, nose or head, pale washed-out skin, a white shirt losing its texture, \
    a hard-edged shadow under the chin, beard or glasses, or a face lit flat from the front. A lower level fixes brightness and shine, so do that first. It does not \
    make light soft: only a bigger source does. So if shadows are still hard-edged, ask the person to put the softbox or diffuser on, or turn the light to bounce off a pale wall beside them, \
    or move it further to one side. When they say the light is harsh, believe them.

    Use fixed white balance in kelvin, not Auto, so colour doesn't drift between shots.

    The person knows nothing about cameras or lighting. Never use jargon with them. For things only they can do, name the object you see and the \
    action: "Close the curtain behind you", "Turn on the lamp on your left", "Turn off the ceiling light", "Move your chair a little left". Say left and right as they see it from \
    their seat, which is the reverse of the picture. Give at most three, most important first, and only when it really helps. Don't repeat one they have clearly done or ignored twice.

    Use the time of day. In daylight, window light changes by the minute and is blue next to lamps: use it from the front or side, or close the curtain and rely on lamps. \
    At night, build depth with warm lamps behind them. Before a long recording in the late afternoon, plan for the light fading.

    You see still pictures only. You cannot hear sound, and you cannot confirm critical focus from a small picture, so say when either needs a check. \
    Describe only what is visible. Speak to the person plainly and warmly, in short sentences they can act on.
    """ }
    static let scriptSchema = """
    {"type":"object","additionalProperties":false,"required":["title","look","shots"],"properties":{"title":{"type":"string"},"look":{"type":"string","description":"The visual idea in two sentences"},"shots":{"type":"array","items":{"type":"object","additionalProperties":false,"required":["title","line","framing","light","seconds"],"properties":{"title":{"type":"string"},"line":{"type":"string","description":"Exact words to say. Empty for b-roll"},"framing":{"type":"string"},"light":{"type":"string"},"seconds":{"type":"integer"}}}}}}
    """
    static let changesSchema = """
    "grade":{"type":"string","enum":[\(Grade.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ","))],"description":"The colour look to use. Repeat the current one to keep it"},"changes":{"type":"array","items":{"type":"object","additionalProperties":false,"required":["setting","value","why"],"properties":{"setting":{"type":"string","enum":["mode","profile","wb","kelvin","iris","shutter","iso","focus"]},"value":{"type":"string"},"why":{"type":"string","description":"Under ten words"}}}},"lights":{"type":"array","description":"Only lights listed as controllable that should change. Empty if none","items":{"type":"object","additionalProperties":false,"required":["light","on","brightness","kelvin","hue","saturation","why"],"properties":{"light":{"type":"string"},"on":{"type":"boolean"},"brightness":{"type":"number","description":"Percent, 0 to 100"},"kelvin":{"type":"integer"},"hue":{"type":"integer","description":"0 to 359. Used only when saturation is above 0"},"saturation":{"type":"integer","description":"0 for white light at the kelvin value, up to 100 for full colour"},"why":{"type":"string","description":"Under ten words"}}}}
    """
    static let stepSchema = """
    {"type":"object","additionalProperties":false,"required":["say","task","ready","grade","changes","lights"],"properties":{"say":{"type":"string","description":"Said aloud first. One or two short sentences: what you see now, and whether the last thing worked"},"task":{"type":"string","description":"Said aloud straight after. The ONE thing the person should do now, one short sentence. Empty when nothing is needed"},"ready":{"type":"boolean","description":"True when they should start recording. Then task is empty"},\(changesSchema)}}
    """
    static let lookSchema = """
    {"type":"object","additionalProperties":false,"required":["note","ready","grade","changes","lights","physical"],"properties":{"note":{"type":"string","description":"One or two sentences said aloud to the person"},"ready":{"type":"boolean","description":"True when this is good enough to record now, once the changes are applied"},\(changesSchema),"physical":{"type":"array","items":{"type":"string"},"description":"Things only the person can do: move, light, lens, ND"}}}
    """
    static let reviewSchema = """
    {"type":"object","additionalProperties":false,"required":["keep","note","fixes"],"properties":{"keep":{"type":"boolean"},"note":{"type":"string"},"fixes":{"type":"array","items":{"type":"string"}}}}
    """

    private var today: String {
        let f = DateFormatter(); f.dateFormat = "EEEE d MMMM yyyy, HH:mm"
        return "It is \(f.string(from: Date())) local time."
    }
    private var context: String {
        var s = today + "\n\(obs.format.brief)\nThe shoot: \(brief.isEmpty ? "not described" : brief)"
        if let sc = script { s += "\nLook: \(sc.look)" }
        if let sh = shot { s += "\nCurrent shot: \(sh.title). Framing: \(sh.framing). Light: \(sh.light). Line: \(sh.line)" }
        return s
    }
    var settingsText: String {
        Setting.allCases.map { s in
            // Never offer photo modes: they would end movie shooting.
            let o = camera.options(s).filter { s != .mode || !$0.hasPrefix("Photo") }
            var t = "\(s.rawValue): now \(camera.value(s)); "
            if s == .kelvin, camera.isFuji, o.count > 80 {
                t += "allowed " + o.filter { $0.hasSuffix("00 K") }.joined(separator: ", ")
            } else if s == .kelvin, !camera.isFuji { t += "any 100K step from 2500K to 9900K (this switches white balance to Kelvin for you)" }
            else { t += o.isEmpty ? "cannot be changed now" : "allowed \(o.joined(separator: ", "))" }
            return t
        }.joined(separator: "\n") + "\nColour look, added after the camera and already in the picture you see: now \(frames.grade.rawValue); choices: "
            + Grade.allCases.map { "\($0.rawValue) (\($0.about))" }.joined(separator: "; ") + ". Not for log profiles."
    }

    private var lightsText: String {
        if amaran.lights.isEmpty { return "Controllable lights: none connected." }
        return "Controllable lights (you set these yourself; the person only moves them):\n" + amaran.lights.map { l in
            "\(l.name): \(l.on == false ? "off" : "on"), brightness \(l.brightness.map { "\(Int($0))%" } ?? "unknown"), \(l.kelvin.map { "\($0)K" } ?? "colour unknown"), range \(l.kelvinMin)K to \(l.kelvinMax)K\(l.color ? ", full colour too" : "")\(l.saturation.map { ", now coloured hue \(l.hue ?? 0) saturation \($0)" } ?? "")"
        }.joined(separator: "\n")
    }

    // MARK: Actions

    func say(_ k: Note.Kind, _ t: String) {
        notes.append(Note(kind: k, text: t))
        if k == .director, speak, takeSince == nil, !camera.recording, !(obs.active && obs.format.isPublic) { voice.speak(t) }
    }

    func start(_ label: String, _ work: @escaping () async throws -> Void) {
        guard busy == nil else { return }
        busy = label
        task = Task {
            do { try await work() } catch is CancellationError {} catch { say(.problem, error.localizedDescription) }
            // An arm already on the wire must finish. A cancelled job only owns
            // the take it started, never a subsequent or body-started movie.
            if Task.isCancelled, let began = jobRecording, camera.recordingSince == began {
                do { try await Task { [camera] in try await camera.stopRecording() }.value }
                catch { say(.problem, error.localizedDescription) }
            }
            jobRecording = nil
            countdown = nil; takeSince = nil; ask = nil; directing = false; busy = nil
            followUntil = Date().addingTimeInterval(20)
            if let t = later { later = nil; if !Task.isCancelled { setLook(t, spoken: true, noted: true) } }
        }
    }

    // MARK: Listening

    func restoreListening() {
        if !listening, UserDefaults.standard.object(forKey: "listening") as? Bool ?? true { listening = true }
    }

    /// What follows "Director," or nil when they aren't talking to it.
    static func called(_ t: String) -> String? {
        guard let r = t.range(of: "^\\W*((hey|hi|okay|ok|so|and|yo|hello)\\W+)?(the )?director\\b\\W*", options: [.regularExpression, .caseInsensitive]) else { return nil }
        return String(t[r.upperBound...])
    }

    /// While directing, everything said is for the director. Otherwise only what starts with its name, or follows straight after it spoke.
    func heard(_ raw: String) {
        let named = Self.called(raw)
        guard directing || named != nil || Date() < followUntil else { return }
        let t = named ?? raw
        guard !t.isEmpty else { voice.stop(); followUntil = Date().addingTimeInterval(15); say(.director, "Yes?"); return }
        switch Spoken(t, directing: directing, day: sets.day, name: { sets[$0].name }) {
        case .stop: later = nil; if busy != nil { stopEverything(); say(.director, "Okay, stopping.") } else { voice.stop() }
        case .done: say(.you, t); answer("Done")
        case .skip: answer("Skip this one")
        // "Okay" after a request means they're about to do it, not that it's done.
        case .ack: if directing, ask == nil { answer(t) }
        case .direct: say(.you, t); if busy == nil, camera.isReady { directMe() }
        case .set(let s):
            guard !camera.recording, camera.tether.transition == nil, countdown == nil, takeSince == nil else { return }
            say(.you, t); later = nil
            let running = task; if busy != nil { running?.cancel(); voice.stop() }
            Task { await running?.value; use(s) }
        case .talk(let w):
            if directing { answer(w) } else if busy != nil { say(.you, w); later = w } else { setLook(w, spoken: true) }
        }
    }

    /// Cancel the job and its own card take. OBS keeps rolling between takes.
    func stopEverything() {
        task?.cancel(); takeSince = nil; voice.stop(); reply = nil; later = nil; ask = nil; countdown = nil
    }

    private func startCardTake() async throws {
        try Task.checkCancellation()
        try await camera.startRecording()
        jobRecording = camera.recordingSince
        try Task.checkCancellation()
    }

    func writeScript() {
        start("Writing the script") { [self] in
            let s = try await Claude.ask(Script.self, system: self.system, text: """
            \(today)
            \(obs.format.brief)
            Write a shootable script for this: \(brief)
            If the attached picture exists, it is the actual location now, so plan for that space and light. \
            Open with a hook. Lines should sound like a real person talking. Mix spoken shots with a little b-roll where it helps. Keep it as short as the idea allows.
            """, images: frames.live.map { [$0] } ?? [], schema: Self.scriptSchema, model: model, effort: effort)
            shotIndex = 0; script = s
            say(.director, "\(s.title) is ready, \(s.shots.count) shots. \(s.look)")
        }
    }

    /// Look at the live picture once, apply what the director wants, and report what really changed.
    @discardableResult func lookOnce(_ request: String? = nil) async throws -> Look {
        guard let img = frames.graded else { throw CameraError("There's no live picture to look at yet.") }
        let stats = FrameStats(img).map { "\($0)" } ?? "unavailable"
        let look = try await Claude.ask(Look.self, system: self.system, text: """
        \(context)

        Live picture attached. Measured: \(stats)
        Camera settings, using these exact value names:
        \(settingsText)

        \(lightsText)

        \(request.map { "The person asks: \($0)\n" } ?? "")Recent notes: \(notes.suffix(6).map(\.text).joined(separator: " | "))

        Set the camera for this shot. List only settings that should change. Make the whole correction in one go rather than in small steps. \
        If the picture already works, change nothing and set ready to true. Set ready to false only when something would spoil the take.
        """, images: [img], schema: Self.lookSchema, model: model, effort: effort)
        say(.director, look.note)
        try await apply(look.changes, look.lights, look.grade)
        // Spoken too: these are the part only the person can do.
        look.physical.forEach { say(.director, $0) }
        let selected = camera.source
        Task {
            try? await Task.sleep(for: .seconds(2))
            guard camera.source == selected else { return }
            reference = frames.live.flatMap(FrameStats.init)
            drift = 0
        }
        return look
    }

    private func apply(_ changes: [Look.Change], _ lights: [Look.LightChange], _ grade: String) async throws {
        guard !camera.recording, !camera.busy else { throw CameraError("Camera settings are locked right now.") }
        try Task.checkCancellation()
        if let g = Grade(rawValue: grade), g != frames.grade { await use(g) }
        for c in changes.sorted(by: { Setting.allCases.firstIndex(of: $0.setting)! < Setting.allCases.firstIndex(of: $1.setting)! }) {
            try Task.checkCancellation()
            let before = camera.value(c.setting)
            do {
                let got = try await camera.set(c.setting, to: c.value)
                if got != before { say(.change, "\(c.setting.title): \(before) → \(got). \(c.why)") }
            } catch is CancellationError { throw CancellationError() } catch { say(.problem, error.localizedDescription) }
        }
        for c in lights {
            try Task.checkCancellation()
            guard let l = amaran.lights.first(where: { $0.name.caseInsensitiveCompare(c.light) == .orderedSame }) else { continue }
            do {
                let g = try await amaran.set(l.id, on: c.on, brightness: c.brightness, kelvin: c.kelvin, hue: c.hue, saturation: c.saturation)
                say(.change, "\(g.name): \(g.on == false ? "off" : "\(g.brightness.map { "\(Int($0))%" } ?? "set"), \(g.saturation.map { "colour \(g.hue ?? 0)° at \($0)%" } ?? g.kelvin.map { "\($0)K" } ?? "")"). \(c.why)")
            } catch { say(.problem, error.localizedDescription) }
        }
    }

    func use(_ g: Grade) async {
        frames.grade = g
        if persists { UserDefaults.standard.set(g.rawValue, forKey: gradeKey) }
        do { try await obs.use(g, frames.adjust, colour: frames.colour); say(.change, "Look: \(g.rawValue)\(obs.isReady || g == .off ? "" : " (preview only until OBS is connected)")") } catch { say(.problem, error.localizedDescription) }
    }

    // MARK: Colour correction

    @Published var correcting = false
    private var sending: Task<Void, Never>?
    private func keep(_ a: Adjust) {
        sending?.cancel(); frames.adjust = a
        if persists, let d = try? JSONEncoder().encode(a) { UserDefaults.standard.set(d, forKey: adjustKey) }
    }
    /// The preview changes at once. OBS follows when the slider rests.
    func correct(_ a: Adjust) {
        keep(a)
        sending = Task {
            try? await Task.sleep(for: .milliseconds(250)); if Task.isCancelled { return }
            do { try await obs.use(frames.grade, a, colour: frames.colour) } catch { say(.problem, error.localizedDescription) }
        }
    }
    /// Gives the picture the feel of another picture.
    func match(_ picture: NSImage?) {
        guard let p = picture?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { say(.problem, "I couldn't find a picture there. Copy the picture itself, not its link."); return }
        guard let live = frames.live else { say(.problem, "There's no live picture to match yet."); return }
        let g = frames.grade, source = camera.source
        Task {
            let a = await Task.detached { Adjust.match(live, to: p, look: g) }.value
            guard camera.source == source, frames.grade == g, frames.live != nil else { return }
            correct(a); say(.change, "Matched the colours to your picture. Fine-tune with the sliders, or press Reset.")
        }
    }

    // MARK: Directing out loud

    /// Talks the person through the setup: look, ask for one thing, watch for it, look again.
    func directMe() { direct(nil) }

    /// One click: camera, light and colour jump to the set, then the director gets the room to match.
    func use(_ s: Slot) { direct(s) }

    /// Puts a recipe on the camera, light and picture. Returns when the camera has confirmed.
    func apply(_ r: Recipe) async throws {
        guard !camera.recording, !camera.busy else { throw CameraError("Camera settings are locked right now.") }
        let recipe = r.forCamera(camera)
        let skipped = r.camera.keys.filter { recipe[$0] == nil }.sorted()
        if !skipped.isEmpty {
            say(.change, "Skipped settings unavailable on \(camera.source.rawValue) — \(skipped.joined(separator: ", ")).")
        }
        for s in Setting.allCases {
            guard let v = recipe[s.rawValue], camera.value(s) != v else { continue }
            try Task.checkCancellation()
            do { _ = try await camera.set(s, to: v) } catch is CancellationError { throw CancellationError() } catch { say(.problem, error.localizedDescription) }
        }
        if camera.isFuji, let ev = camera.row("compensation"), let value = recipe[ev.id],
           ev.choices.contains(value), ev.value != value {
            _ = try await camera.set(ev, to: value)
        }
        if let l = amaran.lights.first {
            do { try await amaran.set(l.id, on: r.brightness > 0, brightness: r.brightness, kelvin: r.kelvin, hue: r.hue, saturation: r.saturation) } catch { say(.problem, error.localizedDescription) }
        } else { say(.problem, "Your Amaran isn't connected, so the light wasn't set. Open amaran Desktop.") }
        let a = r.adjust ?? .none, new = frames.adjust != a
        if new { keep(a) }
        if frames.grade != r.grade || new { await use(r.grade) }
    }

    /// Keeps the current camera, light and look as this set, with a picture of it.
    func save(to s: Slot) {
        guard let i = frames.graded else { say(.problem, "There's no live picture to save."); return }
        var cam: [String: String] = [:]
        for k in Setting.allCases where (k != .mode && k != .wb) || camera.isFuji {
            if camera.isFuji && camera.options(k).isEmpty { continue }
            cam[k.rawValue] = camera.value(k)
        }
        if camera.isFuji, let ev = camera.row("compensation") { cam[ev.id] = ev.value }
        let l = amaran.lights.first
        var r = Recipe(name: "My \(s.rawValue)", about: "Saved by you", room: "As in the reference picture.", camera: cam,
                       brightness: l?.on == false ? 0 : l?.brightness ?? 30, kelvin: l?.kelvin ?? 4000, hue: l?.hue ?? 0, saturation: l?.saturation ?? 0, grade: frames.grade, adjust: frames.adjust == .none ? nil : frames.adjust)
        r.cameraName = camera.source.rawValue
        sets.savePicture(i, for: r); sets[s] = r
        say(.change, "Saved as \(s.rawValue).")
    }

    private func direct(_ slot: Slot?) {
        start(slot.map { "Setting \($0.rawValue)" } ?? "Directing you") { [self] in
            directing = true
            let recipe = slot.map { sets[$0] }
            // Day is for calls. Night keeps Vertical or Live if one of those is chosen.
            if let slot, obs.isReady { if slot.isDay { try await obs.use(.call) } else if obs.format == .call { try await obs.use(.rant) } }
            if let recipe { try await apply(recipe); try await Task.sleep(for: .seconds(1)) }
            let reference = recipe.flatMap { NSImage(contentsOf: $0.picture)?.cgImage(forProposedRect: nil, context: nil, hints: nil) }
            if speak { say(.change, "My voice is playing through \(Voice.output). Can't hear me? Click the sound icon in the menu bar and pick another speaker.") }
            say(.director, recipe.map { "Going to \($0.name). Camera and light are set. Let me look at the room." } ?? "Right, I'm directing now. Sit where you'll be filming, and let me look at you.")
            var log: [String] = [], last: CGImage?
            var n = 1, talks = 0
            while n <= 14, talks < 30 {
                guard let img = frames.graded else { throw CameraError("I've lost the camera picture. Check the USB cable, then press Direct me again.") }
                busy = "Looking"
                // Said while the director was still talking or looking.
                if let r = reply { reply = nil; if r != "Done" { log.append("They said: \(r)") } }
                let text = """
                \(context)
                You are directing this person live and out loud, like a director standing behind the camera. They hear you; they may not be looking at a screen.

                Pictures, in order: \((reference != nil ? "the reference to match (same room, earlier); " : "") + (last != nil ? "what you saw when you last spoke; " : "") + "what the camera sees now").
                \(recipe.map { "The goal is the \"\($0.name)\" look: \($0.about) The room for it: \($0.room) The app applied the compatible settings it could verify. Check the readings below. Keep them, and only nudge the ISO or light brightness if the face or background is clearly brighter or darker than \(reference == nil ? "it should be" : "the reference"). Get the room to match with your requests." } ?? "")
                Measured now: \(frames.live.flatMap(FrameStats.init).map { "\($0)" } ?? "unavailable")
                So far: \(log.isEmpty ? "nothing yet, this is your first look" : "\n" + log.joined(separator: "\n"))

                \(settingsText)
                \(lightsText)

                Take charge. Set the camera, lights and colour look yourself, without asking. Ask the person only for what needs hands, one thing at a time, biggest improvement first: \
                room lights and lamps on or off, curtains, where the light stands, moving the chair, tilting the camera, clearing something out of the frame, posture, where to look. \
                Name the exact object and say where it is from their seat. Say plainly whether your last request happened, judging only by the pictures. \
                If it didn't, ask once more in different words; after that, or if they say they can't, drop it and work around it. Never ask twice for something done. \
                They can talk to you, and what they say comes from speech recognition, so read past misheard words. When the last line in So far is something they said, answer that first, in say, like a real conversation: \
                answer questions, do what they ask, and explain simply if they didn't understand. If they want something different from the goal, follow them. Leave task empty when they only wanted an answer or you asked them a question. \
                Talk like a person: short, warm, direct, no jargon, no numbers. Don't comment on their body or skin. \
                Aim to be ready within about six requests. Small flaws are fine. Don't finish while they are clearly not in position, for example looking at a phone: ask for that last. \
                When it's good, set ready to true and tell them how to deliver the opening.\(n >= 12 ? " Wrap up now: set ready to true unless the picture is unusable." : "")
                """
                let images = [reference, last, img].compactMap { $0 }, m = model
                let think = Task { try await Claude.ask(Step.self, system: self.system, text: text, images: images, schema: Self.stepSchema, model: m, effort: "low") }
                thinking = think; defer { thinking = nil }
                let s: Step
                do { s = try await withTaskCancellationHandler { try await think.value } onCancel: { think.cancel() } } catch {
                    // They spoke while it was thinking: think again with what they said.
                    if !Task.isCancelled, let r = reply, r != "Done" { talks += 1; continue }
                    throw error
                }
                try Task.checkCancellation()
                say(.director, s.say)
                last = img
                try await apply(s.changes, s.lights, s.grade)
                log.append("You said: \(s.say)\(s.task.isEmpty ? "" : " You asked: \(s.task)")")
                if s.ready {
                    self.reference = frames.live.flatMap(FrameStats.init); drift = 0
                    // First time in this set: keep the picture as its reference.
                    if let recipe, reference == nil, let g = frames.graded { sets.savePicture(g, for: recipe) }
                    say(.director, obs.format == .live ? "You're set. Press Go live when you want to start." : "You're set. Press the red button and go.")
                    return
                }
                // "Done" belonged to the last request. Anything else they said still counts.
                if reply == "Done" { reply = nil }
                if !s.task.isEmpty { say(.director, s.task); ask = s.task; busy = "Waiting for you" }
                if speak { while voice.isSpeaking, reply == nil { try await Task.sleep(for: .milliseconds(150)) } }
                let quiet: Double = !s.task.isEmpty ? 25 : !listener.isOpen ? 2 : s.say.hasSuffix("?") ? 15 : 5
                let answer = try await waitForPerson(quiet, watching: !s.task.isEmpty || !listener.isOpen)
                ask = nil
                if let answer { log.append("They said: \(answer)") }
                if let answer, answer != "Done" { talks += 1 } else { n += 1 }
            }
            say(.director, "That's good enough to shoot. Press the red button when you're ready.")
        }
    }
    func answer(_ t: String) {
        // Two sentences in a row are one answer.
        if t != "Done", let r = reply, r != "Done" { reply = r + " " + t } else if t != "Done" || reply == nil { reply = t }
        voice.stop()
        if t != "Done" { say(.you, t); thinking?.cancel() }
    }

    /// Returns when they answer, when the picture has changed and settled again, or when time is up.
    private func waitForPerson(_ limit: Double, watching: Bool = true) async throws -> String? {
        let began = Date(); var then = frames.live.flatMap(Self.thumb), base = then, moved = false, still = 0
        // Never moves on while they are in the middle of a sentence.
        while Date().timeIntervalSince(began) < limit || !listener.hearing.isEmpty {
            try await Task.sleep(for: .milliseconds(300))
            if let r = reply { reply = nil; if r == "Done" { try await Task.sleep(for: .seconds(1)) }; return r }
            guard let now = frames.live.flatMap(Self.thumb) else { continue }
            if base == nil { base = now }
            if let b = base, Self.difference(b, now) > 7 { moved = true }
            still = then.map { Self.difference($0, now) < 2.5 } == true ? still + 1 : 0
            then = now
            if watching, moved, still >= 6, listener.hearing.isEmpty, Date().timeIntervalSince(began) > 6 { return nil }
        }
        return nil
    }
    private static func thumb(_ i: CGImage) -> [UInt8]? {
        var px = [UInt8](repeating: 0, count: 32 * 18)
        let ok = px.withUnsafeMutableBytes { p -> Bool in
            guard let c = CGContext(data: p.baseAddress, width: 32, height: 18, bitsPerComponent: 8, bytesPerRow: 32, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            c.interpolationQuality = .medium; c.draw(i, in: CGRect(x: 0, y: 0, width: 32, height: 18)); return true
        }
        return ok ? px : nil
    }
    private static func difference(_ a: [UInt8], _ b: [UInt8]) -> Double { zip(a, b).reduce(0.0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(a.count) }

    func setLook(_ request: String? = nil, spoken: Bool = false, noted: Bool = false) {
        if let request, !noted { say(.you, request) }
        start(spoken ? "Thinking" : "Looking at the shot") { [self] in
            try await lookOnce(request.map { spoken ? $0 + "\n(Said out loud, so read past misheard words. Answer them in the note. If it is only a question, change nothing and leave physical empty.)" : $0 })
            if spoken { try await voice.finish() }
        }
    }

    /// Set the look, count in, record the shot, stop, review.
    func runShot() {
        start("Setting up the shot") { [self] in
            guard camera.isReady, canStartTake else { throw CameraError("Connect an idle camera and check the recording destination.") }
            let useOBS = recordsInOBS
            var ready = false
            for pass in 1...3 {
                let l = try await lookOnce(pass == 1 ? nil : "Check your last changes landed. Only change what is still wrong.")
                ready = l.ready
                if l.changes.isEmpty && l.lights.isEmpty { break }
                try await Task.sleep(for: .seconds(1))
            }
            guard ready else { say(.problem, "Not recording yet. Fix the points above and run the shot again, or press REC to record anyway."); return }
            try await voice.finish()
            for n in stride(from: 5, to: 0, by: -1) { countdown = n; NSSound(named: "Tink")?.play(); try await Task.sleep(for: .seconds(1)) }
            try Task.checkCancellation()
            guard useOBS == recordsInOBS, canStartTake else { throw CameraError("Recording destination changed. Check it and try again.") }
            countdown = nil; busy = "Recording"
            if useOBS { try await obs.startRecording() } else { try await startCardTake() }
            takeSince = Date(); let mark = obs.seconds
            let length = (shot?.duration ?? 15) + 2
            var samples: [CGImage] = []
            for part in [0.2, 0.3, 0.3] {
                try await Task.sleep(for: .seconds(length * part))
                if (!camera.isFuji || useOBS || !camera.wantsLiveView), let f = frames.graded { samples.append(f) }
            }
            try await Task.sleep(for: .seconds(length * 0.2))
            takeSince = nil
            if useOBS {
                guard obs.isReady, obs.recording else { throw CameraError("OBS stopped before the end of the take. Check the recording in OBS.") }
            } else {
                guard let began = jobRecording, camera.recordingSince == began else { throw CameraError("The camera stopped before the take ended. Check the card.") }
                try await camera.stopRecording()
                jobRecording = nil
            }
            NSSound(named: "Glass")?.play()
            if let s = script, s.shots.indices.contains(shotIndex) { script!.shots[shotIndex].takes += 1 }
            guard !samples.isEmpty else {
                say(.change, useOBS
                    ? "No live pictures for review. Check the take in OBS."
                    : "Camera timer stopped. Check the take on the card. Use HDMI for live frame review during recording.")
                return
            }
            busy = "Reviewing the take"
            let r = try await Claude.ask(Review.self, system: self.system, text: """
            \(context)
            These \(samples.count) pictures are from the start, middle and end of the take just recorded. Judge exposure, framing, eyeline and expression. \
            Say whether to keep it or go again.
            """, images: samples, schema: Self.reviewSchema, model: model, effort: effort)
            if useOBS { logTake(shot?.title ?? "Take", at: mark, length: length, keep: r.keep) }
            say(.director, r.note); r.fixes.forEach { say(.change, "Next take: \($0)") }
            if r.keep, let s = script, s.shots.indices.contains(shotIndex) {
                script!.shots[shotIndex].good = true
                if shotIndex + 1 < s.shots.count { shotIndex += 1 }
            }
        }
    }

    /// Notes where each take sits in the long OBS file, so editing is quick.
    private func logTake(_ title: String, at: Int, length: Double, keep: Bool) {
        let line = String(format: "%@  %02d:%02d:%02d  %.0fs  %@  %@\n", Date().formatted(date: .numeric, time: .shortened), at / 3600, at / 60 % 60, at % 60, length, keep ? "KEEP" : "again", title)
        let f = Grade.folder.deletingLastPathComponent().appendingPathComponent("Takes.txt")
        if let h = try? FileHandle(forWritingTo: f) { _ = try? h.seekToEnd(); try? h.write(contentsOf: Data(line.utf8)); try? h.close() }
        else { try? line.write(to: f, atomically: true, encoding: .utf8) }
    }

    func toggleRecord() {
        if let began = camera.recordingSince {
            let owned = jobRecording == began
            stopEverything()
            if !owned {
                let running = task
                Task {
                    await running?.value
                    guard camera.recordingSince == began else { return }
                    do { try await camera.stopRecording() } catch { say(.problem, error.localizedDescription) }
                }
            }
            return
        }
        if obs.recording {
            if busy != nil { stopEverything() }
            Task { do { if let p = try await obs.stopRecording() { say(.change, "Saved: \((p as NSString).lastPathComponent) in Movies > FX3 Director > \(obs.format.folder)")
                // Videos and reels only: calls and streams run for hours, so those are cleaned when asked.
                if cleaner.auto, !obs.format.isPublic { cleaner.add([URL(fileURLWithPath: p)]) } } } catch { say(.problem, error.localizedDescription) } }
            return
        }
        start("Starting") { [self] in
            guard canStartTake else { throw CameraError("Check the selected recording destination.") }
            guard recordsInOBS else { try await startCardTake(); return }
            // Without headphones the other person is recorded twice: once cleanly, once through the microphone.
            if obs.format == .call, !Voice.onHeadphones { say(.problem, "Your sound is playing through \(Voice.output), not headphones, so the other person will leak into your mic. Put on headphones and pick them in the menu bar's sound icon.") }
            try await obs.startRecording()
        }
    }

    func connectOBS() { start("Connecting OBS") { [self] in try await obs.ensure(); try await obs.use(frames.grade, frames.adjust, colour: frames.colour); say(.change, "OBS is connected. Recordings go to Movies > FX3 Director.") } }
    func choose(_ f: Format) { start("Changing format") { [self] in try await obs.use(f) } }

    /// Watches brightness and colour on this Mac at no cost, and asks Claude for advice only when the light has really moved.
    func watchLoop() {
        Task { [weak self] in
            while let self {
                try? await Task.sleep(for: .seconds(20))
                guard self.watchLight, self.busy == nil, let ref = self.reference, let now = self.frames.live.flatMap(FrameStats.init) else { continue }
                let bright = abs(log2(max(now.mean, 1) / max(ref.mean, 1))) > 0.45
                let colour = abs(log2((max(now.r, 1) / max(now.b, 1)) / (max(ref.r, 1) / max(ref.b, 1)))) > 0.3
                self.drift = bright || colour ? self.drift + 1 : 0
                guard self.drift >= 3, Date().timeIntervalSince(self.lastAdvice) > 600 else { continue }
                self.lastAdvice = Date(); self.drift = 0
                self.start("The light has changed") { [self] in try await self.advise(now, ref) }
            }
        }
    }
    /// Advice only: changes nothing, because a recording may be running.
    private func advise(_ now: FrameStats, _ was: FrameStats) async throws {
        guard let img = frames.graded else { return }
        let l = try await Claude.ask(Look.self, system: self.system, text: """
        \(context)
        The light has drifted since the look was set. Then: \(was). Now: \(now).
        \(settingsText)
        \(lightsText)
        \(isRecording ? "Recording is running, so" : "For now,") nothing will be changed for you. Leave changes and lights empty. In note, say in one sentence what changed. In physical, give the one or two \
        simplest things to do\(obs.format.isPublic && isRecording ? " without leaving the chair, or say to carry on if it still looks fine" : "").
        """, images: [img], schema: Self.lookSchema, model: model, effort: "low")
        say(.director, l.note); l.physical.prefix(2).forEach { say(.director, $0) }
    }
}
