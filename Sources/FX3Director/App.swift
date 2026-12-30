import SwiftUI
import AVFoundation

@MainActor final class Store: ObservableObject {
    let frames = FrameStore()
    let camera: Camera, hdmi: HDMI, director: Director, amaran = Amaran()
    init() {
        camera = Camera(frames: frames); hdmi = HDMI(frames: frames); director = Director(camera: camera, frames: frames, amaran: amaran)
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
        if CommandLine.arguments.contains("--fujifilm") { TetherApp.main(); return }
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
                    if CommandLine.arguments.contains("--demo") { store.camera.startDemo() } else { store.camera.start() }
                    store.amaran.start(); store.director.watchLoop()
                    // Already open: attach quietly. Never launches OBS by itself.
                    if !CommandLine.arguments.contains("--demo"), !CommandLine.arguments.contains("--snapshot") { store.director.hearOrNot() }
                    if OBS.running != nil, !CommandLine.arguments.contains("--demo") { store.director.connectOBS() }
                    Tests.snapshotIfAsked()
                }
        }
        TetherWindow(controller: tether.controller)
        LEDLYDWindow()
    }
}

struct RootView: View {
    @Environment(\.openWindow) private var openWindow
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
                    if !camera.isReady && hdmi.activeID == nil { ConnectHelp(camera: camera, hdmi: hdmi) }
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
                .overlay { if camera.recording || obs.active { Rectangle().strokeBorder(.red, lineWidth: 4) } }
                settingsBar
            }
            Divider()
            DirectorPane(d: director, camera: camera).frame(width: 370)
        }
    }

    private var rolling: Bool { camera.recording || obs.recording }

    private var topBar: some View {
        HStack(spacing: 14) {
            Group {
                switch camera.link {
                case .searching: Label("Looking for the FX3", systemImage: "cable.connector")
                case .connecting(let n): Label("Connecting to \(n)", systemImage: "cable.connector")
                case .ready(let n): Label(n, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                case .problem: Label("Camera needs attention", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
            if let t = camera.recordingSince {
                Text(t, style: .timer).monospacedDigit().bold().foregroundStyle(.red)
            }
            if obs.active {
                Text((obs.streaming ? "LIVE " : "REC ") + String(format: "%d:%02d:%02d", obs.seconds / 3600, obs.seconds / 60 % 60, obs.seconds % 60)).monospacedDigit().bold().foregroundStyle(.red)
            }
            Spacer()
            if let m = camera.minutesLeft { Text("\(m) min on card").foregroundStyle(.secondary) }
            if let b = camera.battery { Label("\(b)%", systemImage: "battery.75").foregroundStyle(b < 20 ? .red : .secondary) }
            Toggle("Guides", isOn: $ui.guides)
            Toggle("Prompter", isOn: $ui.prompter)
            Menu(hdmi.activeID == nil ? "View: USB" : "View: HDMI") {
                Button("Fujifilm X-S20…") { openWindow(id: "usb-camera") }
                Button("USB from FX3") { hdmi.stop(); camera.wantsLiveView = true }
                ForEach(hdmi.devices, id: \.uniqueID) { d in
                    Button("HDMI: \(d.localizedName)") { camera.wantsLiveView = false; Task { await hdmi.use(d); if hdmi.activeID == nil { camera.wantsLiveView = true } } }
                }
                Divider()
                Toggle("Tell me when the light changes", isOn: $director.watchLight)
                Button("Rescan") { hdmi.rescan() }
                Button(camera.demo ? "Leave demo" : "Demo camera") { camera.demo ? camera.stopDemo() : camera.startDemo() }
            }.fixedSize()
        }
        .toggleStyle(.checkbox).font(.callout).padding(.horizontal, 14).frame(height: 44)
    }

    private var settingsBar: some View {
        HStack(spacing: 6) {
            ForEach(Setting.allCases, id: \.self) { s in
                let field = CameraReadout(id: s.rawValue, title: s.title, value: camera.value(s), choices: camera.options(s))
                Menu {
                    ForEach(field.choices, id: \.self) { o in
                        Button(o) { Task { do { _ = try await camera.set(s, to: o) } catch { director.say(.problem, error.localizedDescription) } } }
                    }
                } label: {
                    CameraSettingLabel(field: field)
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .disabled(field.choices.isEmpty || camera.recording)
            }
            Button { director.toggleRecord() } label: {
                HStack { Image(systemName: rolling ? "stop.fill" : "circle.fill"); Text(rolling ? "Stop" : "REC") }.frame(width: 74)
            }
            .buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
            .help(obs.isReady ? "Records in OBS" : "Records on the camera's card")
            .disabled((!camera.isReady && !obs.isReady) || (director.busy != nil && !rolling))
        }
        .padding(.horizontal, 14).frame(height: 66)
    }
}

struct Viewer: View {
    @ObservedObject var frames: FrameStore
    var guides: Bool
    var body: some View {
        if let i = frames.image {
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

struct ConnectHelp: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var camera: Camera
    @ObservedObject var hdmi: HDMI
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connect your FX3").font(.title2).bold()
            if case .problem(let t) = camera.link { Text(t).foregroundStyle(.orange) }
            Text("1. On the FX3, turn on Remote Shooting (PC Remote) and choose USB.\n2. Plug a USB-C data cable into the camera's USB-C port and this Mac.\n3. If the camera asks, choose Remote Shooting.\n4. Quit Imaging Edge and Photos, which can hold the camera.")
                .lineSpacing(5)
            if let e = hdmi.error { Text(e).foregroundStyle(.orange) }
            HStack {
                Button("Reconnect") { camera.reconnect() }
                Button("Try the demo camera") { camera.startDemo() }
                Button("Fujifilm X-S20…") { openWindow(id: "usb-camera") }
            }
        }
        .frame(maxWidth: 460, alignment: .leading).padding(24)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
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
            SetsRow(d: d, sets: d.sets, obs: d.obs)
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
                    .disabled(d.busy != nil || camera.recording || !camera.isReady || (d.obs.active && d.obs.format.isPublic))
                Button { d.runShot() } label: { Text("Run this shot").frame(maxWidth: .infinity) }.disabled(d.busy != nil || camera.recording || !camera.isReady)
            }.controlSize(.large)
        }
        .padding(14)
    }
}
