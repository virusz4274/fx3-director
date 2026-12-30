import StudioCore
import AppKit
import AVFoundation

struct Shot: Codable, Identifiable, Equatable {
    var id = UUID()
    var title: String, line: String, framing: String, light: String, seconds: Int
    var takes = 0, good = false
    enum CodingKeys: String, CodingKey { case id, title, line, framing, light, seconds, takes, good }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try c.decode(String.self, forKey: .title); line = try c.decode(String.self, forKey: .line)
        framing = try c.decode(String.self, forKey: .framing); light = try c.decode(String.self, forKey: .light)
        seconds = try c.decode(Int.self, forKey: .seconds)
        takes = try c.decodeIfPresent(Int.self, forKey: .takes) ?? 0; good = try c.decodeIfPresent(Bool.self, forKey: .good) ?? false
    }
    var hasLines: Bool { !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Long enough to actually say the line at a relaxed pace.
    var duration: Double { max(Double(seconds), Double(line.split(separator: " ").count) / 2.3, 3) }
}
struct Script: Codable, Equatable {
    var title: String, look: String
    var shots: [Shot]
    var selectedShotID: UUID?
}
struct Look: Decodable {
    struct Change: Decodable { var setting: Setting; var value: String; var why: String }
    var note: String, ready: Bool, grade: String, changes: [Change], lights: [ProposedLight], physical: [String]
}
struct Step: Decodable { var say: String, task: String, ready: Bool, grade: String, changes: [Look.Change], lights: [ProposedLight] }
struct DriftAdvice: Decodable { var note: String, physical: [String] }
struct Review: Decodable { var keep: Bool; var note: String; var fixes: [String] }
struct Note: Identifiable { enum Kind { case director, you, change, problem, take }; let id = UUID(); var kind: Kind; var text: String }

@MainActor final class Director: ObservableObject {
    @Published var brief = ""
    @Published var script: Script? { didSet { save() } }
    @Published var shotIndex = 0 { didSet { if oldValue != shotIndex { save() } } }
    @Published private(set) var scriptProblem: String?
    private(set) var scriptUnreadable = false
    private var savedShotID: UUID?
    @Published var notes: [Note] = []
    @Published var takeFeedback: (note: Note, route: RecordingRoute)?
    @Published var busy: String?
    @Published var countdown: Int?
    @Published var speak = true { didSet { if canSavePreferences { defaults.set(speak, forKey: "speakNotes") } } }
    private let liveAdvisor: StudioAdvisor
    private let demoAdvisor = StudioAdvisor(offline: true)
    var advisor: StudioAdvisor { camera.demo && persists ? demoAdvisor : liveAdvisor }
    let lighting: StudioLighting
    let sceneLibrary: SceneLibrary
    @Published var sceneRecovery: SceneRecovery?
    let camera: Camera, frames: FrameStore, amaran: Amaran, obs = OBS(), sets: Sets, cleaner: CleanQueue
    let journal: TakeJournal
    private let defaults: UserDefaults
    private let scriptFile: StudioStorage.ArchiveFile
    private var restoring = false
    private var canSavePreferences: Bool { persists && !camera.demo && !restoring }
    var manualTake: TakeCoordinator?
    var manualTakeWithMarkers: UUID?
    var runningTake: TakeCoordinator?
    var takeMonitor: Task<Void, Never>?
    @Published var recorderBusy = false
    /// When the current take began, for the prompter. OBS keeps rolling between takes.
    @Published var takeSince: Date?
    /// Off means no picture is ever sent unless the person asks for something.
    @Published var watchLight = false { didSet { if canSavePreferences { defaults.set(watchLight, forKey: "watchLight") } } }
    private var reference: FrameStats?, drift = 0, lastAdvice = Date.distantPast
    var isRecording: Bool { camera.recording || obs.active }
    private var gradeKey: String { "grade" + camera.source.preferenceSuffix }
    private var adjustKey: String { "adjust" + camera.source.preferenceSuffix }
    @Published private var protectedColourKeys = Set<String>()
    var colourProblem: String? {
        guard !protectedColourKeys.isEmpty, !camera.demo else { return nil }
        let fields = protectedColourKeys.count == 2 ? "look and correction" :
            protectedColourKeys.contains(gradeKey) ? "look" : "correction"
        return "Couldn’t load the saved \(fields) for \(camera.source.rawValue). Changes to the \(fields) are temporary."
    }

    private func loadColour() {
        let grade = defaults.string(forKey: gradeKey).flatMap(Grade.init(rawValue:))
        let adjust = defaults.data(forKey: adjustKey).flatMap { try? JSONDecoder().decode(Adjust.self, from: $0) }
        var invalid = Set<String>()
        if grade == nil && defaults.object(forKey: gradeKey) != nil { invalid.insert(gradeKey) }
        if adjust == nil && defaults.object(forKey: adjustKey) != nil { invalid.insert(adjustKey) }
        protectedColourKeys = invalid
        frames.grade = grade ?? .off
        frames.adjust = adjust ?? .none
    }

    /// Explicit recovery affects only this source and never calls the hardware or OBS.
    func replaceUnreadableColour(for source: CameraSource) {
        guard source == camera.source, canSavePreferences, !editsLocked, busy == nil,
              frames.adjust.valid, let data = try? JSONEncoder().encode(frames.adjust) else { return }
        if protectedColourKeys.contains(gradeKey) { defaults.set(frames.grade.rawValue, forKey: gradeKey) }
        if protectedColourKeys.contains(adjustKey) { defaults.set(data, forKey: adjustKey) }
        protectedColourKeys.removeAll()
    }

    @Published var preferOBS = false
    var targetsOBS: Bool {
        if camera.demo && persists { return false }
        return preferOBS || camera.prefersOBS && obs.isReady
    }
    var recordsInOBS: Bool { targetsOBS && obs.isReady }
    var uncertain: Bool { camera.recordingUnknown || obs.recordingUnknown }
    var editsLocked: Bool { isRecording || uncertain || countdown != nil || recorderBusy || camera.busy || obs.commandInFlight }
    var canStartTake: Bool {
        guard !recorderBusy, !uncertain, !camera.busy, !camera.recording, !obs.commandInFlight else { return false }
        return targetsOBS ? obs.isReady && !obs.streaming : (camera.canRecord && !obs.active)
    }

    func select(_ source: CameraSource, hdmi: HDMI, demo: Bool = false, connect: Bool = true) {
        guard busy == nil, !editsLocked else { return }
        hdmi.stop()
        sending?.cancel()
        reference = nil
        drift = 0
        preferOBS = false
        start("Selecting camera") { [self] in
            let previous = camera.source, wasDemo = camera.demo
            await camera.select(source, demo: demo, connect: connect)
            if persists && (previous != camera.source || (wasDemo && !camera.demo)) { loadColour() }
            if persists && wasDemo && !camera.demo {
                restoring = true
                loadDirectionPreferences()
                cleaner.restorePreference()
                sets.restorePreference()
                shotIndex = script?.shots.firstIndex { $0.id == savedShotID } ?? 0
                restoring = false
            }
            if camera.prefersOBS && obs.isReady { preferOBS = true }
            if obs.isReady && !camera.demo { try await obs.use(frames.grade, frames.adjust, colour: outputColour) }
        }
    }
    var task: Task<Void, Never>?
    let voice = Voice()
    let listener = Listener()
    private var openingListener: Task<Void, Never>?
    @Published private(set) var prompting = false

    // Keep the user's listening preference, but never route a reading or mic test
    // through the Director command parser, even inside its follow-up window.
    func setPrompting(_ enabled: Bool, resume: Bool = true) {
        guard prompting != enabled else { return }
        prompting = enabled
        followUntil = .distantPast
        if !resume { listening = false }
        else { refreshListener() }
    }

    private func refreshListener() {
        let previous = openingListener
        previous?.cancel()
        guard listening, !prompting else { listener.close(); return }
        // A cancelled attempt may still be waiting for macOS permission or capture startup.
        openingListener = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled, let self, listening, !prompting else { return }
            await listener.open()
        }
    }

    /// Listening requires an explicit action each session.
    @Published var listening = false {
        didSet { refreshListener() }
    }
    private var thinking: Task<Step, Error>?, later: String?, followUntil = Date.distantPast
    /// What the person has been asked to do, shown large on the picture.
    @Published var ask: String?
    @Published var directing = false
    private var reply: String?
    private func loadDirectionPreferences() {
        speak = defaults.object(forKey: "speakNotes") as? Bool ?? true
        watchLight = defaults.object(forKey: "watchLight") as? Bool ?? false
    }

    init(camera: Camera, frames: FrameStore, amaran: Amaran? = nil, advisor: StudioAdvisor? = nil,
         defaults: UserDefaults = .standard, directory: URL = StudioStorage.directory) {
        let offline = StudioStorage.offline || camera.simulatedOnly
        self.defaults = defaults
        scriptFile = StudioStorage.ArchiveFile(directory.appendingPathComponent("script.json"))
        journal = TakeJournal(directory: directory)
        cleaner = CleanQueue(defaults: offline ? nil : defaults)
        self.liveAdvisor = advisor ?? StudioAdvisor(offline: offline, defaults: defaults)
        sets = Sets(directory: directory, enabled: !offline, defaults: defaults)
        sceneLibrary = SceneLibrary(directory: directory, enabled: !offline)
        self.camera = camera; self.frames = frames; self.amaran = amaran ?? Amaran()
        lighting = StudioLighting(amaran: self.amaran, demo: offline, defaults: defaults)
        lighting.profileBusy = { [weak self] in self?.busy != nil || self?.takeSince != nil }
        lighting.isLocked = { [weak self] in
            guard let self else { return true }
            return editsLocked || (camera.demo && !lighting.demo)
        }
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
            return prompting || editsLocked || takeSince != nil ||
                countdown != nil || (voice.isSpeaking && !Voice.onHeadphones)
        }
        cleaner.busyRecording = { [weak self] in self?.isRecording ?? false }
        cleaner.canSavePreference = { [weak self] in self?.canSavePreferences == true }
        sets.canSavePreference = { [weak self] in self?.canSavePreferences == true }
        cleaner.report = { [weak self] ok, t in self?.say(ok ? .change : .problem, t) }
        obs.onLost = { [weak self] t in self?.say(.problem, t) }
        guard !offline else { return }
        // Loading must not trigger autosave, even if a file is unreadable.
        defer { persists = true }
        loadDirectionPreferences()
        loadColour()
        if let raw = defaults.string(forKey: "studio.outputFormat"), let format = Format(rawValue: raw) {
            obs.format = format
        }
        do {
            guard let stored = try scriptFile.load(Script.self) else { return }
            guard Set(stored.shots.map(\.id)).count == stored.shots.count,
                  stored.shots.allSatisfy({ $0.takes >= 0 && $0.takes < Int.max }) else {
                throw CameraError("Invalid saved shot progress.")
            }
            script = stored
            if let id = stored.selectedShotID { shotIndex = stored.shots.firstIndex { $0.id == id } ?? 0 }
            savedShotID = shot?.id
        } catch {
            scriptUnreadable = true
            scriptProblem = "Couldn’t open script.json. The file is unchanged. Check it in Application Support before saving a new script."
        }
    }
    var persists = false
    func save() {
        guard canSavePreferences, !scriptUnreadable, var copy = script else { return }
        copy.selectedShotID = shot?.id
        do {
            try scriptFile.save(copy)
            savedShotID = copy.selectedShotID
            scriptProblem = nil
        } catch let conflict as StudioStorage.Conflict {
            scriptUnreadable = true
            scriptProblem = conflict.localizedDescription
            say(.problem, conflict.localizedDescription)
        } catch {
            let message = "Couldn’t save the script, selected shot and take counts. Check disk space and permissions."
            scriptProblem = message
            say(.problem, message)
        }
    }

    var shot: Shot? { script.flatMap { $0.shots.indices.contains(shotIndex) ? $0.shots[shotIndex] : nil } }

    // MARK: Prompts

    var cameraPrompt: String {
        guard camera.isReady else { return "Only a preview may be available. Do not assume a camera model or offer camera changes." }
        guard cameraAIEnabled else {
            return "Camera adjustments are disabled. Leave changes empty. Work with the available lights, colour look and framing."
        }
        return camera.source.advice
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
    above 35% at night or 50% in daylight unless asked; if a face still looks dark, raise the ISO only if allowed. Account for any permitted camera changes when you choose exposure.

    Check for harsh light every time, and be strict. Signs: a shiny hot patch on the forehead, nose or head, pale washed-out skin, a white shirt losing its texture, \
    a hard-edged shadow under the chin, beard or glasses, or a face lit flat from the front. A lower level fixes brightness and shine, so do that first. It does not \
    make light soft: only a bigger source does. So if shadows are still hard-edged, ask the person to put the softbox or diffuser on, or turn the light to bounce off a pale wall beside them, \
    or move it further to one side. When they say the light is harsh, believe them.

    If white balance is adjustable, use a fixed temperature in kelvin so colour doesn't drift between shots.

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
    var changesSchema: String {
        let settings = editableSettings
        let keys = settings.map { "\"\($0.rawValue)\"" }.joined(separator: ",")
        let allowed = keys.isEmpty ? "" : ",\"enum\":[\(keys)]"
        let grades = Grade.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ",")
        return """
        "grade":{"type":"string","enum":[\(grades)]},
        "changes":{"type":"array","maxItems":\(settings.count),"items":{"type":"object","additionalProperties":false,
          "required":["setting","value","why"],"properties":{"setting":{"type":"string"\(allowed)},"value":{"type":"string"},"why":{"type":"string"}}}},
        "lights":\(lighting.schema)
        """
    }
    var stepSchema: String { """
    {"type":"object","additionalProperties":false,"required":["say","task","ready","grade","changes","lights"],"properties":{"say":{"type":"string"},"task":{"type":"string"},"ready":{"type":"boolean"},\(changesSchema)}}
    """ }
    var lookSchema: String { """
    {"type":"object","additionalProperties":false,"required":["note","ready","grade","changes","lights","physical"],"properties":{"note":{"type":"string"},"ready":{"type":"boolean"},\(changesSchema),"physical":{"type":"array","items":{"type":"string"}}}}
    """ }
    static let driftSchema = """
    {"type":"object","additionalProperties":false,"required":["note","physical"],"properties":{"note":{"type":"string"},"physical":{"type":"array","items":{"type":"string"}}}}
    """
    static let reviewSchema = """
    {"type":"object","additionalProperties":false,"required":["keep","note","fixes"],"properties":{"keep":{"type":"boolean"},"note":{"type":"string"},"fixes":{"type":"array","items":{"type":"string"}}}}
    """

    private var today: String {
        let f = DateFormatter(); f.dateFormat = "EEEE d MMMM yyyy, HH:mm"
        return "It is \(f.string(from: Date())) local time."
    }
    var context: String {
        var s = today + "\n\(obs.format.brief)\nThe shoot: \(brief.isEmpty ? "not described" : brief)"
        if let sc = script { s += "\nLook: \(sc.look)" }
        if let sh = shot { s += "\nCurrent shot: \(sh.title). Framing: \(sh.framing). Light: \(sh.light). Line: \(sh.line)" }
        return s
    }
    var settingsText: String {
        let controls = cameraAIEnabled ? Setting.allCases.map { s in
            // Never offer photo modes: they would end movie shooting.
            let o = camera.options(s).filter { s != .mode || !$0.hasPrefix("Photo") }
            var t = "\(s.rawValue): now \(camera.value(s)); "
            if s == .kelvin, o.count > 80 {
                t += "allowed " + o.filter { $0.hasSuffix("00 K") }.joined(separator: ", ")
            } else if s == .kelvin, let hint = camera.kelvinHint { t += hint }
            else { t += o.isEmpty ? "cannot be changed now" : "allowed \(o.joined(separator: ", "))" }
            return t
        }.joined(separator: "\n") : "Camera adjustments are disabled. Leave changes empty."
        return controls + "\nColour look, added after the camera and already in the picture you see: now \(frames.grade.rawValue); choices: "
            + Grade.allCases.map { "\($0.rawValue) (\($0.about))" }.joined(separator: "; ") + ". Not for log profiles."
    }

    private var lightsText: String { lighting.advice }

    // MARK: Actions

    func say(_ k: Note.Kind, _ t: String) {
        notes.append(Note(kind: k, text: t))
        if k == .director, speak, takeSince == nil, !camera.recording, !uncertain, !(obs.active && obs.format.isPublic) { voice.speak(t) }
    }

    func start(_ label: String, _ work: @escaping () async throws -> Void) {
        guard busy == nil else { return }
        busy = label
        let jobAdvisor = advisor
        jobAdvisor.beginJob()
        task = Task {
            do {
                try Task.checkCancellation()
                try await work()
            } catch is CancellationError {
            } catch { say(.problem, error.localizedDescription) }
            await cleanupTimedTake()
            jobAdvisor.endJob()
            countdown = nil; takeSince = nil; ask = nil; directing = false; busy = nil
            followUntil = Date().addingTimeInterval(20)
            if let t = later { later = nil; if !Task.isCancelled { setLook(t, spoken: true, noted: true) } }
        }
    }

    // MARK: Listening

    /// What follows "Director," or nil when they aren't talking to it.
    static func called(_ t: String) -> String? {
        guard let r = t.range(of: "^\\W*((hey|hi|okay|ok|so|and|yo|hello)\\W+)?(the )?director\\b\\W*", options: [.regularExpression, .caseInsensitive]) else { return nil }
        return String(t[r.upperBound...])
    }

    /// While directing, everything said is for the director. Otherwise only what starts with its name, or follows straight after it spoke.
    func heard(_ raw: String) {
        guard !prompting else { return }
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
            guard !editsLocked, takeSince == nil else { return }
            guard sets.available else { say(.problem, sets.problem ?? "Quick Sets are unavailable."); return }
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

    func writeScript(replacing current: Script? = nil) {
        guard script == current, !scriptUnreadable, !editsLocked, !camera.demo || !persists else { return }
        start("Writing the script") { [self] in
            let s = try await advisor.ask(Script.self, task: .script, system: self.system, text: """
            \(today)
            \(obs.format.brief)
            Write a shootable script for this: \(brief)
            If the attached picture exists, it is the actual location now, so plan for that space and light. \
            Open with a hook. Lines should sound like a real person talking. Mix spoken shots with a little b-roll where it helps. Keep it as short as the idea allows.
            """, images: advisor.includeScriptImage ? frames.live.map { [$0] } ?? [] : [], schema: Self.scriptSchema)
            try Task.checkCancellation()
            guard (1...50).contains(s.shots.count), s.title.count <= 250, s.look.count <= 2000,
                  s.shots.allSatisfy({ (1...600).contains($0.seconds) && $0.duration <= 600 &&
                      $0.line.count <= 5000 && $0.title.count <= 250 && $0.framing.count <= 1000 && $0.light.count <= 1000 }),
                  s.shots.reduce(0, { $0 + $1.duration }) <= 3600 else { throw AIError.invalidAnswer }
            guard script == current, !editsLocked else { throw CameraError("The shoot changed. Check your script before replacing it.") }
            // Reset selection without first writing shot zero into the previous script.
            restoring = true
            shotIndex = 0
            restoring = false
            script = s
            guard scriptProblem == nil else { return }
            say(.director, "\(s.title) is ready, \(s.shots.count) shots. \(s.look)")
        }
    }

    /// Look at the live picture once, apply what the director wants, and report what really changed.
    @discardableResult func lookOnce(_ request: String? = nil) async throws -> Look {
        guard let img = frames.graded else { throw CameraError("There's no live picture to look at yet.") }
        let stats = FrameStats(img).map { "\($0)" } ?? "unavailable"
        let baseline = proposalBaseline
        let look = try await advisor.ask(Look.self, task: .look, system: self.system, text: """
        \(context)

        Live picture attached. Measured: \(stats)
        Camera settings, using these exact value names:
        \(settingsText)

        \(lightsText)

        \(request.map { "The person asks: \($0)\n" } ?? "")

        Set up this shot using only the permitted controls. List only settings that should change. Make the whole correction in one go rather than in small steps. \
        If the picture already works, change nothing and set ready to true. Set ready to false only when something would spoil the take.
        """, images: [img], schema: lookSchema)
        try await apply(look.changes, look.lights, look.grade, baseline: baseline)
        say(.director, look.note)
        // Spoken too: these are the part only the person can do.
        look.physical.forEach { say(.director, $0) }
        let selected = camera.sessionID
        Task {
            try? await Task.sleep(for: .seconds(2))
            guard camera.sessionID == selected else { return }
            reference = frames.live.flatMap(FrameStats.init)
            drift = 0
        }
        return look
    }

    func use(_ g: Grade) async {
        do { try await setGrade(g) } catch { say(.problem, error.localizedDescription) }
    }

    func setGrade(_ g: Grade) async throws {
        guard !editsLocked else { throw CameraError("The look is locked during a take.") }
        frames.grade = g
        if canSavePreferences, !protectedColourKeys.contains(gradeKey) { defaults.set(g.rawValue, forKey: gradeKey) }
        if !camera.demo { try await obs.use(g, frames.adjust, colour: outputColour) }
        say(.change, "Look: \(g.rawValue)\(obs.isReady || g == .off ? "" : " (preview only until OBS is connected)")")
    }

    // MARK: Colour correction

    @Published var correcting = false
    private var sending: Task<Void, Never>?
    func keep(_ a: Adjust) {
        sending?.cancel(); frames.adjust = a
        if canSavePreferences, !protectedColourKeys.contains(adjustKey),
           let d = try? JSONEncoder().encode(a) { defaults.set(d, forKey: adjustKey) }
    }
    /// The preview changes at once. OBS follows when the slider rests.
    func correct(_ a: Adjust) {
        guard !editsLocked else { return }
        keep(a)
        sending = Task {
            try? await Task.sleep(for: .milliseconds(250)); if Task.isCancelled || editsLocked || camera.demo { return }
            do { try await obs.use(frames.grade, a, colour: outputColour) } catch { say(.problem, error.localizedDescription) }
        }
    }
    /// Gives the picture the feel of another picture.
    func match(_ picture: NSImage?) {
        guard let p = picture?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { say(.problem, "I couldn't find a picture there. Copy the picture itself, not its link."); return }
        guard let live = frames.live else { say(.problem, "There's no live picture to match yet."); return }
        let g = frames.grade, source = camera.sessionID
        Task {
            let a = await Task.detached { Adjust.match(live, to: p, look: g) }.value
            guard camera.sessionID == source, frames.grade == g, frames.live != nil else { return }
            correct(a); say(.change, "Matched the colours to your picture. Fine-tune with the sliders, or press Reset.")
        }
    }

    // MARK: Directing out loud

    /// Talks the person through the setup: look, ask for one thing, watch for it, look again.
    func directMe() { direct(nil) }

    func coach(_ slot: Slot) { direct(slot) }

    private func direct(_ slot: Slot?) {
        start(slot.map { "Setting \($0.rawValue)" } ?? "Directing you") { [self] in
            directing = true
            let recipe = try slot.map { try sets.recipe(for: $0) }
            if let recipe { try await apply(recipe); try await Task.sleep(for: .seconds(1)) }
            let reference = canSavePreferences ? recipe.flatMap {
                NSImage(contentsOf: $0.picture)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            } : nil
            if speak { say(.change, "My voice is playing through \(Voice.output). Can't hear me? Click the sound icon in the menu bar and pick another speaker.") }
            say(.director, recipe.map { "Going to \($0.name). Check the changes above. Let me look at the room." } ?? "Right, I'm directing now. Sit where you'll be filming, and let me look at you.")
            var log: [String] = [], last: CGImage?
            var n = 1, talks = 0
            while n <= 14, talks < 30 {
                guard let img = frames.graded else { throw CameraError("I've lost the camera picture. Check the camera connection, then press Direct me again.") }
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

                Take charge. Use only permitted controls for the camera, lights and colour look. Ask the person only for what needs hands, one thing at a time, biggest improvement first: \
                room lights and lamps on or off, curtains, where the light stands, moving the chair, tilting the camera, clearing something out of the frame, posture, where to look. \
                Name the exact object and say where it is from their seat. Say plainly whether your last request happened, judging only by the pictures. \
                If it didn't, ask once more in different words; after that, or if they say they can't, drop it and work around it. Never ask twice for something done. \
                They can talk to you, and what they say comes from speech recognition, so read past misheard words. When the last line in So far is something they said, answer that first, in say, like a real conversation: \
                answer questions, do what they ask, and explain simply if they didn't understand. If they want something different from the goal, follow them. Leave task empty when they only wanted an answer or you asked them a question. \
                Talk like a person: short, warm, direct, no jargon, no numbers. Don't comment on their body or skin. \
                Aim to be ready within about six requests. Small flaws are fine. Don't finish while they are clearly not in position, for example looking at a phone: ask for that last. \
                When it's good, set ready to true and tell them how to deliver the opening.\(n >= 12 ? " Wrap up now: set ready to true unless the picture is unusable." : "")
                """
                let images = [reference, last, img].compactMap { $0 }
                let baseline = proposalBaseline
                let think = Task { try await self.advisor.ask(Step.self, task: .direction, system: self.system, text: text, images: images, schema: self.stepSchema) }
                thinking = think; defer { thinking = nil }
                let s: Step
                do { s = try await withTaskCancellationHandler { try await think.value } onCancel: { think.cancel() } } catch {
                    // They spoke while it was thinking: think again with what they said.
                    if !Task.isCancelled, let r = reply, r != "Done" { talks += 1; continue }
                    throw error
                }
                try Task.checkCancellation()
                try await apply(s.changes, s.lights, s.grade, baseline: baseline)
                say(.director, s.say)
                last = img
                log.append("You said: \(s.say)\(s.task.isEmpty ? "" : " You asked: \(s.task)")")
                if s.ready {
                    self.reference = frames.live.flatMap(FrameStats.init); drift = 0
                    // First time in this set: keep the picture as its reference.
                    if canSavePreferences, let recipe, reference == nil, let g = frames.graded {
                        sets.savePicture(g, for: recipe)
                    }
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

    var outputColour: CameraColour { camera.isReady ? frames.colour : .neutral }

    func connectOBS() {
        guard !camera.demo, !StudioStorage.offline, !camera.recording else { return }
        start("Connecting OBS") { [self] in
            try await obs.ensure()
            if camera.prefersOBS { preferOBS = true }
            if !obs.active { try await obs.use(frames.grade, frames.adjust, colour: outputColour) }
            say(.change, "OBS is connected. Check the recording scene and audio inputs.")
        }
    }
    func choose(_ f: Format) {
        guard canSavePreferences else { return }
        start("Changing format") { [self] in
            try await obs.use(f)
            if obs.format == f { defaults.set(f.rawValue, forKey: "studio.outputFormat") }
        }
    }

    /// Watches brightness and colour on this Mac at no cost, and asks the selected advisor for help only when the light has really moved.
    func watchLoop() {
        Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                guard let self else { return }
                guard self.watchLight, self.advisor.allowsBackground, self.busy == nil, let ref = self.reference, let now = self.frames.live.flatMap(FrameStats.init) else { continue }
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
        let session = camera.sessionID
        let l = try await advisor.ask(DriftAdvice.self, task: .drift, system: self.system, text: """
        The light has drifted since the look was set. Then: \(was). Now: \(now).
        \(settingsText)
        \(lightsText)
        \(isRecording ? "Recording is running, so" : "For now,") nothing will be changed for you. In note, say in one sentence what changed. In physical, give the one or two \
        simplest things to do\(obs.format.isPublic && isRecording ? " without leaving the chair, or say to carry on if it still looks fine" : "").
        """, images: [img], schema: Self.driftSchema)
        guard camera.sessionID == session, !Task.isCancelled, watchLight, advisor.allowsBackground else { return }
        say(.director, l.note); l.physical.prefix(2).forEach { say(.director, $0) }
    }
}
