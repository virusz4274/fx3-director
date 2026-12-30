import SwiftUI
import AVFoundation

@MainActor final class Store: ObservableObject {
    let frames = FrameStore()
    let camera: Camera, hdmi: HDMI, director: Director, amaran = Amaran()
    init() {
        camera = Camera(frames: frames, simulatedOnly: CommandLine.arguments.contains("--demo")); hdmi = HDMI(frames: frames); director = Director(camera: camera, frames: frames, amaran: amaran)
    }
}

/// Plain object instead of @State, which needs full Xcode to compile.
@MainActor final class UIState: ObservableObject {
    @Published var guides = true
    @Published var prompter = true
    @Published var ask = ""
    @Published var confirmLive = false
}

@main struct Main {
    @MainActor static func main() {
        setvbuf(stdout, nil, _IOLBF, 0)
        if CommandLine.arguments.contains("--selftest") {
            let a = Tests.offline()
            Task {
                let b = await Tests.lights()
                let c = await Tests.ledlyd()
                let d = await Tests.ledlydRig()
                let e = await Tests.ledlydRecovery()
                let usb = await Tests.tethered()
                exit(a && b && c && d && e && usb ? 0 : 1)
            }
            RunLoop.main.run()
        }
        if CommandLine.arguments.contains("--talktest") {
            Task { exit(await Tests.talk() ? 0 : 1) }
            RunLoop.main.run()
        }
        if CommandLine.arguments.contains("--directortest") {
            Task { exit(await Tests.director() ? 0 : 1) }
            RunLoop.main.run()
        }
        if CommandLine.arguments.contains("--shottest") {
            Task { exit(await Tests.wholeShot() ? 0 : 1) }
            RunLoop.main.run()
        }
        if CommandLine.arguments.contains("--setall") {
            Task { exit(await Tests.setAll() ? 0 : 1) }
            RunLoop.main.run()
        }
        if CommandLine.arguments.contains("--obstest") {
            Task { exit(await Tests.realOBS() ? 0 : 1) }
            RunLoop.main.run()
        }
        if CommandLine.arguments.contains("--cleantest") {
            Task { exit(await Tests.skin() ? 0 : 1) }
            RunLoop.main.run()
        }
        if CommandLine.arguments.contains("--matchpairs") {
            Task { exit(await Tests.pairs() ? 0 : 1) }
            RunLoop.main.run()
        }
        if CommandLine.arguments.contains("--fit") { exit(Tests.fit() ? 0 : 1) }
        if CommandLine.arguments.contains("--matchtest") {
            Task { exit(await Tests.match() ? 0 : 1) }
            RunLoop.main.run()
        }
        if CommandLine.arguments.contains("--soundtest") {
            Task { exit(await Tests.callSound() ? 0 : 1) }
            RunLoop.main.run()
        }
        if CommandLine.arguments.contains("--showreel") {
            Task { exit(await Tests.showreel() ? 0 : 1) }
            RunLoop.main.run()
        }
        if CommandLine.arguments.contains("--moods") {
            Task { exit(await Tests.moods() ? 0 : 1) }
            RunLoop.main.run()
        }
        if CommandLine.arguments.contains("--shootrefs") {
            Task { exit(await Tests.shootReferences() ? 0 : 1) }
            RunLoop.main.run()
        }
        if CommandLine.arguments.contains("--directtest") {
            Task { exit(await Tests.realDirect() ? 0 : 1) }
            RunLoop.main.run()
        }
        if CommandLine.arguments.contains("--gradetest") {
            Task { exit(await Tests.realGrade() ? 0 : 1) }
            RunLoop.main.run()
        }
        if CommandLine.arguments.contains("--rectest") {
            Task { exit(await Tests.realRecord() ? 0 : 1) }
            RunLoop.main.run()
        }
        if CommandLine.arguments.contains("--lighttest") {
            Task { exit(await Tests.realLight() ? 0 : 1) }
            RunLoop.main.run()
        }
        if CommandLine.arguments.contains("--looktest") {
            Task { exit(await Tests.realLook() ? 0 : 1) }
            RunLoop.main.run()
        }
        if CommandLine.arguments.contains("--probe") {
            Task { exit(await Tests.probe() ? 0 : 1) }
            RunLoop.main.run()
        }
        if CommandLine.arguments.contains("--ledlyd") {
            LEDLYDApp.main()
        } else {
            DirectorApp.main()
        }
    }
}

struct DirectorApp: App {
    @NSApplicationDelegateAdaptor(TetherLifecycle.self) private var tether
    @StateObject private var store = Store()
    var body: some Scene {
        Window("FX3 Director", id: "main") {
            RootView(camera: store.camera, director: store.director, hdmi: store.hdmi, obs: store.director.obs, frames: store.frames)
                .frame(minWidth: 1080, minHeight: 680).background(Color(nsColor: .windowBackgroundColor)).preferredColorScheme(.dark)
                .onAppear {
                    NSApp.setActivationPolicy(.regular); NSApp.activate()
                    guard tether.camera == nil else { return }
                    tether.camera = store.camera
                    let demo = CommandLine.arguments.contains("--demo")
                    let fuji = CommandLine.arguments.contains("--fujifilm")
                    store.camera.onDetected = { [weak director = store.director, weak hdmi = store.hdmi] in
                        guard let hdmi, hdmi.activeID == nil else { return }
                        director?.select(.fuji, hdmi: hdmi, connect: false)
                    }
                    if !demo && !fuji && !CommandLine.arguments.contains("--snapshot") {
                        store.camera.onSonyOrEmptyScan = { [weak director = store.director] in
                            guard let director, !director.camera.isFuji else { return }
                            director.restoreListening()
                            if OBS.running != nil { director.connectOBS() }
                        }
                    }
                    if fuji {
                        store.director.select(.fuji, hdmi: store.hdmi, demo: demo, connect: demo)
                    } else if demo { store.camera.startDemo() } else { store.camera.start() }
                    if !demo { store.amaran.start() }
                    store.director.watchLoop()
                    if !fuji || demo { Tests.snapshotIfAsked() }
                }
                .onDisappear {
                    if store.camera.isFuji && store.director.busy == nil { store.camera.disconnect() }
                }
        }
        LEDLYDWindow()
    }
}

struct RootView: View {
    @ObservedObject var camera: Camera
    @ObservedObject var director: Director
    @ObservedObject var hdmi: HDMI
    @ObservedObject var obs: OBS
    let frames: FrameStore
    @StateObject private var ui = UIState()

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                topBar
                ZStack {
                    Color.black
                    Viewer(frames: frames, guides: ui.guides)
                    if !camera.isReady && hdmi.activeID == nil { CameraConnection(camera: camera, director: director, hdmi: hdmi) }
                    if camera.isFuji, hdmi.activeID == nil, camera.isReady {
                        if let transition = camera.tether.transition {
                            Label(transition, systemImage: "clock").font(.title3)
                        } else if camera.recording {
                            VStack(spacing: 10) {
                                Label("Recording on camera", systemImage: "record.circle").foregroundStyle(.red).font(.title2.bold())
                                Text("USB preview resumes after stop. Use HDMI to monitor a take.").foregroundStyle(.secondary)
                            }
                        } else if camera.tether.applying {
                            ProgressView("Checking the camera…")
                        } else if !camera.tether.supportsPreview {
                            Text("USB preview unavailable. Choose HDMI in View.")
                        } else {
                            PreviewRate(frames: camera.tether.frames)
                        }
                    }
                    if let n = director.countdown { Text("\(n)").font(.system(size: 180, weight: .semibold)).monospacedDigit().shadow(radius: 20) }
                    if let a = director.ask {
                        VStack {
                            Spacer()
                            VStack(spacing: 14) {
                                Text(a).font(.system(size: 32, weight: .semibold)).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                                HStack {
                                    Button("Done") { director.answer("Done") }.buttonStyle(.borderedProminent)
                                    Button("I can't do that") { director.answer("I can't do that") }
                                    Button("Skip") { director.answer("Skip this one") }
                                }.controlSize(.large)
                                HearingLine(d: director, l: director.listener, big: true)
                            }.padding(20).frame(maxWidth: 760).background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 12))
                        }.padding(20)
                    }
                    if ui.prompter, !director.directing, let s = director.shot, !s.line.isEmpty, camera.isReady {
                        VStack { Prompter(shot: s, since: director.takeSince ?? camera.recordingSince); Spacer() }.padding(16)
                    }
                }
                .overlay(alignment: .bottom) {
                    if camera.isFuji, hdmi.activeID != nil, let problem = camera.tether.problem {
                        Text(problem).padding().background(.black.opacity(0.85)).foregroundStyle(.orange)
                    }
                }
                .overlay { if camera.recording || obs.active { Rectangle().strokeBorder(.red, lineWidth: 4) } }
                settingsBar
            }
            Divider()
            DirectorPane(d: director, camera: camera, obs: obs).frame(width: 370)
        }
    }

    private var rolling: Bool { camera.recording || obs.recording }

    private var topBar: some View {
        HStack(spacing: 14) {
            Menu {
                ForEach(CameraSource.allCases, id: \.self) { source in
                    Button(source.rawValue) { director.select(source, hdmi: hdmi, demo: camera.demo, connect: source == .sony || camera.demo) }
                }
                Divider()
                if camera.isReady {
                    Button("Disconnect") { camera.disconnect() }
                } else {
                    Button(camera.isFuji ? "Connect in standby" : "Reconnect") { camera.reconnect() }
                        .disabled(camera.connecting)
                }
                if !CommandLine.arguments.contains("--demo") {
                    Button(camera.demo ? "Leave demo" : "Try demo") {
                        director.select(camera.source, hdmi: hdmi, demo: !camera.demo, connect: !camera.demo || !camera.isFuji)
                    }
                }
            } label: {
                Label(camera.source.rawValue + (camera.demo ? " · Demo" : ""),
                      systemImage: camera.isReady ? "checkmark.circle.fill" : "cable.connector")
            }.fixedSize().disabled(director.busy != nil || camera.busy || director.isRecording)
            if let t = camera.recordingSince {
                HStack(spacing: 4) { Text("CAM"); Text(t, style: .timer) }.monospacedDigit().bold().foregroundStyle(.red)
            }
            if obs.active {
                Text((obs.streaming ? "LIVE " : "OBS ") + String(format: "%d:%02d:%02d", obs.seconds / 3600, obs.seconds / 60 % 60, obs.seconds % 60)).monospacedDigit().bold().foregroundStyle(.red)
            }
            Spacer()
            if let m = camera.minutesLeft, !camera.recording { Text("\(m) min on card").foregroundStyle(.secondary) }
            if let b = camera.battery, !camera.recording { Label("\(b)%", systemImage: "battery.75").foregroundStyle(b < 20 ? .red : .secondary) }
            Toggle("Guides", isOn: $ui.guides)
            Toggle("Prompter", isOn: $ui.prompter)
            Menu(hdmi.activeID == nil ? "View: USB" : "View: HDMI") {
                Button("USB from " + camera.source.rawValue) { hdmi.stop(); camera.wantsLiveView = true }
                ForEach(hdmi.devices, id: \.uniqueID) { d in
                    Button("HDMI: \(d.localizedName)") { camera.wantsLiveView = false; Task { await hdmi.use(d); if hdmi.activeID == nil { camera.wantsLiveView = true } } }
                }
                Divider()
                Toggle("Tell me when the light changes", isOn: $director.watchLight)
                Button("Rescan") { hdmi.rescan() }
                if camera.isFuji && (obs.isReady || director.fujiRecordsInOBS) {
                    Divider()
                    Toggle("Record in OBS", isOn: $director.fujiRecordsInOBS)
                        .disabled(director.isRecording || director.busy != nil)
                    Text("Check the HDMI input in OBS before recording.")
                }
            }.fixedSize().disabled(camera.busy || director.isRecording || director.busy != nil)
        }
        .toggleStyle(.checkbox).font(.callout).padding(.horizontal, 14).frame(height: 44)
    }

    private var settingsBar: some View {
        HStack(spacing: 12) {
            let fields = camera.settings
            let columns = camera.isFuji ? 5 : Setting.allCases.count
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 40), spacing: 6), count: columns), spacing: 10) {
                ForEach(fields) { field in
                    CameraControl(field: field) { option in
                        Task {
                            do { _ = try await camera.set(field, to: option) }
                            catch { director.say(.problem, error.localizedDescription) }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .disabled(camera.busy || camera.recording || director.busy != nil)
            Button { director.toggleRecord() } label: {
                HStack {
                    Image(systemName: rolling ? "stop.fill" : "circle.fill")
                    Text(rolling ? "Stop" : director.targetsOBS ? "REC OBS" : "REC")
                }.frame(width: 82)
            }
            .buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
            .help(director.targetsOBS ? "Check the selected scene and camera input in OBS." : "Records on the camera’s card")
            .disabled(camera.busy || (!rolling && (!director.canStartTake || director.busy != nil)))
        }.padding(.horizontal, 14).frame(height: camera.isFuji ? 108 : 66)
    }
}

private struct PreviewRate: View {
    @ObservedObject var frames: TetherFrames
    var body: some View {
        if let image = frames.image {
            VStack { Spacer(); HStack {
                Text("\(image.width) × \(image.height)   \(frames.fps) fps")
                    .font(.caption.monospacedDigit()).padding(6)
                    .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 5))
                Spacer()
            }}.padding(10).allowsHitTesting(false)
        }
    }
}

struct Viewer: View {
    @ObservedObject var frames: FrameStore
    var guides: Bool
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            if let i = frames.graded {
                Image(decorative: i, scale: 1).resizable().aspectRatio(contentMode: .fit)
                    .overlay {
                        if guides {
                            GeometryReader { g in
                                Path { p in
                                    for k in [1.0, 2.0] {
                                        p.move(to: .init(x: g.size.width * k / 3, y: 0)); p.addLine(to: .init(x: g.size.width * k / 3, y: g.size.height))
                                        p.move(to: .init(x: 0, y: g.size.height * k / 3)); p.addLine(to: .init(x: g.size.width, y: g.size.height * k / 3))
                                    }
                                }.stroke(.white.opacity(0.25), lineWidth: 1)
                            }
                        }
                    }
            }
        }
    }
}

struct Prompter: View {
    let shot: Shot; let since: Date?
    var body: some View {
        TimelineView(.animation(paused: since == nil)) { t in
            let p = since.map { min(1, max(0, t.date.timeIntervalSince($0) / shot.duration)) } ?? 0
            Text(shot.line).font(.system(size: 30, weight: .medium)).lineSpacing(6).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 720)
                .visualEffect { c, g in c.offset(y: -max(0, g.size.height - 110) * p) }
                .frame(height: 120, alignment: .top).clipped()
                .padding(.horizontal, 20).padding(.vertical, 10)
                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
        }
    }
}

struct OBSRow: View {
    @ObservedObject var d: Director
    @ObservedObject var obs: OBS
    @StateObject private var ui = UIState()
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Format", selection: Binding(get: { obs.format }, set: { d.choose($0) })) { ForEach(Format.allCases) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).labelsHidden().disabled(obs.active || d.busy != nil)
            switch obs.state {
            case .ready:
                HStack {
                    Label("OBS connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    Spacer()
                    if obs.format == .live { Button(obs.streaming ? "End stream" : "Go live") { ui.confirmLive = true } }
                }.font(.callout)
                Meters(s: obs.sound, call: obs.format == .call)
                .confirmationDialog(obs.streaming ? "End the live stream?" : "Go live now? People will be able to see and hear you.", isPresented: $ui.confirmLive) {
                    Button(obs.streaming ? "End stream" : "Go live") { let end = obs.streaming; d.start(end ? "Ending stream" : "Going live") { if end { try await obs.stopStream() } else { try await obs.startStream() } } }
                }
            case .connecting: Label("Connecting to OBS", systemImage: "record.circle").font(.callout).foregroundStyle(.secondary)
            case .off, .problem:
                if case .problem(let t) = obs.state { Text(t).font(.callout).foregroundStyle(.orange) }
                Button("Connect OBS") { d.connectOBS() }.disabled(d.busy != nil)
            }
        }
    }
}

/// Shows that each voice is really arriving in OBS.
struct Meters: View {
    @ObservedObject var s: SoundLevels
    var call: Bool
    var body: some View {
        VStack(spacing: 5) { bar("You", s.levels.you); if call { bar("Them", s.levels.them) } }
    }
    private func bar(_ n: String, _ v: Double) -> some View {
        let db = v > 0 ? 20 * log10(v) : -60, k = max(0, min(1, (db + 60) / 60))
        return HStack(spacing: 8) {
            Text(n).font(.caption).foregroundStyle(.secondary).frame(width: 34, alignment: .leading)
            GeometryReader { g in
                ZStack(alignment: .leading) { Capsule().fill(.quaternary); Capsule().fill(db > -3 ? .red : .green).frame(width: g.size.width * k) }
            }.frame(height: 5)
        }.accessibilityElement().accessibilityLabel("\(n) sound level").accessibilityValue(db > -50 ? "Sound coming in" : "Silent")
    }
}

struct LightsRow: View {
    @ObservedObject var a: Amaran
    @Environment(\.openWindow) private var openWindow
    var locked: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button { openWindow(id: "ledlyd") } label: {
                    Label("LEDLYD Integration", systemImage: "lightbulb")
                }
                Group {
                    switch a.state {
                    case .ready: EmptyView()
                    case .notInstalled: Text("Install amaran Desktop to use amaran lights.")
                    case .notRunning: Text("Open amaran Desktop to use amaran lights.")
                    case .noLights: Text("Add a light in amaran Desktop.")
                    case .problem(let t): Text(t).foregroundStyle(.orange)
                    }
                }.font(.caption).foregroundStyle(.secondary)
            }
            if a.state == .ready {
                ForEach(a.lights) { l in LightControl(a: a, l: l) }.disabled(locked)
            }
        }
    }
}

struct CleanRow: View {
    @ObservedObject var c: CleanQueue
    let folder: URL
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Toggle("Clean up skin in new videos", isOn: $c.auto).help("Makes a cleaned copy after each video or reel. Calls and streams are cleaned only when you choose them.")
                Spacer()
                Button("Clean a video\u{2026}") {
                    let p = NSOpenPanel(); p.allowedContentTypes = [.movie]; p.allowsMultipleSelection = true; p.directoryURL = folder; p.prompt = "Clean"
                    if p.runModal() == .OK { c.add(p.urls) }
                }
            }
            if let n = c.current {
                HStack {
                    ProgressView(value: c.progress) { Text("Cleaning \(n)\(c.waiting > 0 ? ", \(c.waiting) more" : "")").font(.caption).lineLimit(1) }
                    Button("Cancel") { c.stop() }.controlSize(.small)
                }
            }
        }
    }
}

struct GradeRow: View {
    @ObservedObject var d: Director
    @ObservedObject var frames: FrameStore
    var body: some View {
        HStack {
            Picker("Look", selection: Binding(get: { frames.grade }, set: { g in Task { await d.use(g) } })) { ForEach(Grade.allCases) { Text($0.rawValue).tag($0) } }
            Button(frames.adjust == .none ? "Correct\u{2026}" : "Corrected\u{2026}") { d.correcting.toggle() }
                .help("Colour correction, or match the colours of any picture")
                .popover(isPresented: $d.correcting, arrowEdge: .trailing) { CorrectView(d: d, frames: frames) }
        }
    }
}

struct LightControl: View {
    let a: Amaran; let l: Light
    var body: some View {
        HStack {
            Toggle(isOn: Binding(get: { l.on ?? true }, set: { v in Task { try? await a.set(l.id, on: v) } })) { Text(l.name).lineLimit(1) }
            Spacer()
            Menu(l.brightness.map { "\(Int($0))%" } ?? "Level") {
                ForEach([1, 5, 10, 20, 30, 40, 50, 60, 80, 100], id: \.self) { v in Button("\(v)%") { Task { try? await a.set(l.id, brightness: Double(v)) } } }
            }.fixedSize()
            Menu(l.saturation.map { _ in "Colour" } ?? l.kelvin.map { "\($0)K" } ?? "Kelvin") {
                ForEach([2700, 3200, 3600, 4000, 4500, 5000, 5600, 6500].filter { $0 >= l.kelvinMin && $0 <= l.kelvinMax }, id: \.self) { v in Button("\(v)K") { Task { try? await a.set(l.id, kelvin: v) } } }
                if l.color {
                    Divider()
                    ForEach([("Amber", 30), ("Red", 0), ("Magenta", 310), ("Blue", 230), ("Teal", 185)], id: \.0) { n, h in Button(n) { Task { try? await a.set(l.id, hue: h, saturation: 80) } } }
                }
            }.fixedSize()
        }
    }
}

/// What the director hears, as it is said.
struct HearingLine: View {
    @ObservedObject var d: Director
    @ObservedObject var l: Listener
    let big: Bool
    var body: some View {
        if d.listening, l.isOpen {
            let idle = big && !l.inCall ? "Or just say it: \u{201C}Done\u{201D}, \u{201C}I can't\u{201D}, or ask me anything" : l.inCall ? "Not listening while you're on a call" : d.isRecording ? "Not listening while you record" : d.directing ? "Listening. Just talk to me." : "Say \u{201C}Director\u{201D}, then what you want"
            Label(l.hearing.isEmpty ? idle : l.hearing, systemImage: l.hearing.isEmpty ? "mic" : "waveform")
                .font(big ? .title3 : .callout).foregroundStyle(l.hearing.isEmpty ? .secondary : .primary).lineLimit(big ? 2 : 1).truncationMode(.head)
                .frame(maxWidth: big ? nil : .infinity, alignment: .leading)
        }
    }
}

struct DirectorPane: View {
    @ObservedObject var d: Director
    @ObservedObject var camera: Camera
    @ObservedObject var obs: OBS
    @StateObject private var ui = UIState()
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Director").font(.title3).bold()
                Spacer()
                Menu(d.model.contains("opus") ? "Opus 5.6" : "Sonnet 5.6") {
                    Button("Opus 5.6 (best eye)") { d.model = "claude-opus-5-6" }
                    Button("Sonnet 5.6 (faster)") { d.model = "claude-sonnet-5-6" }
                    Divider()
                    Picker("Effort", selection: $d.effort) { ForEach(["low", "medium", "high"], id: \.self) { Text($0.capitalized) } }
                }.fixedSize()
                Toggle(isOn: $d.listening) { Image(systemName: d.listening ? "mic" : "mic.slash") }
                    .toggleStyle(.button).help("Talk to the director").accessibilityLabel("Listen to me")
                Toggle(isOn: $d.speak) { Image(systemName: d.speak ? "speaker.wave.2" : "speaker.slash") }
                    .toggleStyle(.button).help("Speak the director's notes").accessibilityLabel("Speak notes")
            }
            OBSRow(d: d, obs: d.obs)
            SetsRow(d: d, sets: d.sets, obs: obs, camera: camera)
            TextField("What are we making today? Where, what mood, how long?", text: $d.brief, axis: .vertical)
                .lineLimit(2...5).textFieldStyle(.roundedBorder)
            Button(d.script == nil ? "Write the script" : "Write a new script") { d.writeScript() }
                .disabled(d.brief.isEmpty || d.busy != nil)

            if let s = d.script {
                Text(s.title).font(.headline)
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(Array(s.shots.enumerated()), id: \.element.id) { i, sh in
                            Button { d.shotIndex = i } label: {
                                HStack(alignment: .top) {
                                    Image(systemName: sh.good ? "checkmark.circle.fill" : "circle").foregroundStyle(sh.good ? .green : .secondary)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(sh.title).fontWeight(.medium)
                                        Text(sh.framing).font(.caption).foregroundStyle(.secondary).lineLimit(i == d.shotIndex ? 4 : 1)
                                    }
                                    Spacer()
                                    Text(sh.takes > 0 ? "\(sh.takes)×" : "\(sh.seconds)s").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                                }
                                .padding(8).contentShape(Rectangle())
                                .background(i == d.shotIndex ? Color.accentColor.opacity(0.25) : .clear, in: RoundedRectangle(cornerRadius: 7))
                            }.buttonStyle(.plain).disabled(d.busy != nil)
                        }
                    }
                }.frame(maxHeight: 210)
            }
            LightsRow(a: d.amaran, locked: camera.recording)
            GradeRow(d: d, frames: d.frames)
            CleanRow(c: d.cleaner, folder: d.obs.folder)
            Divider()
            ScrollViewReader { sc in
                ScrollView {
                    VStack(alignment: .leading, spacing: 9) {
                        ForEach(d.notes) { n in
                            Text(n.text).font(n.kind == .change ? .callout : .body)
                                .foregroundStyle(n.kind == .problem ? AnyShapeStyle(.orange) : n.kind == .director ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                                .frame(maxWidth: .infinity, alignment: n.kind == .you ? .trailing : .leading).textSelection(.enabled).id(n.id)
                        }
                    }
                }.onChange(of: d.notes.count) { if let l = d.notes.last { withAnimation { sc.scrollTo(l.id, anchor: .bottom) } } }
            }
            if let b = d.busy {
                HStack { ProgressView().controlSize(.small); Text(b).foregroundStyle(.secondary); Spacer(); Button("Stop") { d.stopEverything() }.keyboardShortcut(.escape, modifiers: []) }
            }
            HearingLine(d: d, l: d.listener, big: false)
            HStack {
                TextField("Tell the director, e.g. moodier", text: $ui.ask).textFieldStyle(.roundedBorder)
                    .onSubmit { let t = ui.ask; if !t.isEmpty, d.directing { ui.ask = ""; d.answer(t) } else if !t.isEmpty, d.busy == nil { ui.ask = ""; d.setLook(t) } }
                Button("Set the look") { d.setLook() }.disabled(d.busy != nil || camera.recording)
            }
            HStack {
                Button { d.directMe() } label: { Text("Direct me").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
                    .disabled(d.busy != nil || camera.busy || camera.recording || !camera.isReady || (d.obs.active && d.obs.format.isPublic))
                Button { d.runShot() } label: { Text("Run this shot").frame(maxWidth: .infinity) }.disabled(d.busy != nil || camera.busy || camera.recording || !camera.isReady || !d.canStartTake)
            }.controlSize(.large)
        }
        .padding(14)
    }
}
