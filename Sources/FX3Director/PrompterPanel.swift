import SwiftUI
import AVFoundation

private final class PrompterDialog: ObservableObject {
    @Published var showLayout = false
    @Published var showMarkers = false
    @Published var selectedPreset = ""
    @Published var newPreset = false
    @Published var deletePreset = false
    @Published var shotProblem: String?
}

private final class PrompterMicrophones: ObservableObject {
    @Published var inputs: [AVCaptureDevice] = []
}

struct PrompterPanel: View {
    @ObservedObject var session: PrompterSession
    @ObservedObject var director: Director
    @ObservedObject var camera: Camera
    @ObservedObject var obs: OBS
    @Binding var showShotLines: Bool
    let hasPreview: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var dialog = PrompterDialog()
    @FocusState private var editing: Bool

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let frame = session.frame {
                        Label(displayName, systemImage: icon(session.display)).font(.headline)
                        Text(session.followsShots ? "Source: Director shot" : "Source: My script")
                            .font(.callout).foregroundStyle(Color.primary.opacity(0.76))
                        if session.followsShots { shotPicker }
                        if session.destination == .browser { BrowserAddress(web: session.web) }
                        if frame.kind == "silent" {
                            Text("No lines for this shot.").foregroundStyle(Color.primary.opacity(0.76))
                        } else {
                            PrompterTransport(session: session, web: session.web, frame: frame)
                        }
                    } else {
                        displayPicker
                        Text("Reading source").font(.headline)
                        Picker("Read", selection: Binding(get: { readsDraft }, set: { session.useDraft = $0 })) {
                            Text("Director shots").tag(false)
                            Text("My script").tag(true)
                        }.pickerStyle(.segmented).labelsHidden()
                        if readsDraft { editor } else { automaticShots }
                        if session.display == .browser {
                            Label("Use trusted Wi-Fi. Anyone on this network with the link can open the reader.",
                                  systemImage: "wifi").font(.callout).foregroundStyle(Color.primary.opacity(0.76))
                        }
                    }
                    if let problem = dialog.shotProblem {
                        HStack(alignment: .top) {
                            warning(problem)
                            Spacer(minLength: 0)
                            Button("Dismiss") { dialog.shotProblem = nil }.buttonStyle(.link)
                        }
                    }
                    Divider()
                    PrompterAudio(session: session, speech: session.speech)
                    Divider()
                    DisclosureGroup("Text and layout", isExpanded: $dialog.showLayout) {
                        appearance.padding(.top, 10)
                    }
                    if session.destination == .window {
                        Text("In the reader window, Space pauses or plays. Use ↑ and ↓ for words and ← and → for sections.")
                            .font(.callout).foregroundStyle(Color.primary.opacity(0.76))
                    }
                    if let message = session.settingsProblem { warning(message) }
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            }.id(session.destination?.rawValue ?? "setup")
            Divider()
            VStack(spacing: 8) {
                if let problem = session.problem { warning(problem) }
                if session.active {
                    Button { session.end() } label: {
                        Text("End Prompter").frame(maxWidth: .infinity)
                    }.controlSize(.large).help("Stop prompting and return to setup. Recording is unaffected.")
                } else {
                    Button {
                        editing = false
                        if readsDraft { session.start() } else { session.startShots() }
                    } label: {
                        Text(startTitle).frame(maxWidth: .infinity)
                    }.controlSize(.large).buttonStyle(.borderedProminent)
                        .disabled(readsDraft ? session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty :
                            director.shot == nil)
                }
            }.padding(14)
        }
        .onDisappear { session.stopTest() }
        .alert("Save Preset", isPresented: $dialog.newPreset) {
            TextField("Name", text: $dialog.selectedPreset)
            Button("Cancel", role: .cancel) {}
            Button("Save") { session.savePreset(dialog.selectedPreset) }
                .disabled(dialog.selectedPreset.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .confirmationDialog("Delete “\(dialog.selectedPreset)”?", isPresented: $dialog.deletePreset, titleVisibility: .visible) {
            Button("Delete Preset", role: .destructive) { session.removePreset(dialog.selectedPreset) }
        }
    }

    // A separate draft never silently overrides an available Director shot.
    // An explicit choice remains in effect when moving between the panels.
    static func readsDraft(selection: Bool?, hasShot: Bool) -> Bool { selection ?? !hasShot }
    private var readsDraft: Bool { Self.readsDraft(selection: session.useDraft, hasShot: director.shot != nil) }

    private var displayName: String {
        switch session.display {
        case .browser: "Phone or tablet"
        case .window: "Mac window"
        case .overlay: "Camera overlay"
        }
    }

    private var startTitle: String {
        if session.display == .browser { return "Connect phone or tablet" }
        if readsDraft { return "Start Prompter" }
        if session.display == .window { return "Open shot reader" }
        return session.followsVoice ? "Start voice prompter" : "Open shot controls"
    }

    private var displayPicker: some View {
        Picker("Display", selection: Binding(get: { session.display }, set: { session.choose($0) })) {
            Text("Camera overlay").tag(PrompterDestination.overlay)
            Text("Mac window").tag(PrompterDestination.window)
            Text("Phone or tablet").tag(PrompterDestination.browser).disabled(session.localOnly)
        }.pickerStyle(.menu)
    }

    @ViewBuilder private var shotPicker: some View {
        if let script = director.script, !script.shots.isEmpty {
            let context = ShotChecklistActions.Context(director: director)
            Picker("Shot", selection: Binding(get: { director.shotIndex }, set: { index in
                guard script.shots.indices.contains(index) else { return }
                do {
                    try ShotChecklistActions.select(script.shots[index].id, expecting: context,
                                                    director: director, reader: session)
                    dialog.shotProblem = nil
                } catch { dialog.shotProblem = error.localizedDescription }
            })) {
                ForEach(Array(script.shots.enumerated()), id: \.element.id) { index, shot in
                    Text("\(index + 1). \(shot.title)").tag(index)
                }
            }
            .lineLimit(1).disabled(!director.canChangeShot)
            .help("Choose a shot between takes. OBS can keep recording between marked sections.")
        }
    }

    private var automaticShots: some View {
        VStack(alignment: .leading, spacing: 8) {
            shotPicker
            if session.display == .overlay {
                Toggle("Automatic shot lines", isOn: $showShotLines)
                    .help("Show the shot over the preview when no separate reader is running.")
            }
            Group {
                if director.shot == nil {
                    Text("Choose a shot in Director, or use My script to paste your own lines.")
                } else if director.shot?.hasLines != true {
                    Text("No lines for this shot. The next shot with dialogue will appear automatically.")
                } else if session.display == .browser {
                    Text("Scan the QR code once for this session. Each shot appears on the same screen.")
                } else if session.display == .window || session.followsVoice {
                    Text("Start once for this shoot. Each take starts at the first line.")
                } else if !showShotLines || !hasPreview {
                    Text("Open shot controls to read or rehearse over the preview.")
                } else if reduceMotion {
                    Text("Reduce Motion is on. Scroll the preview lines by hand.")
                } else {
                    Text("Ready to record. Lines scroll with the take. Open shot controls to rehearse.")
                }
            }.font(.callout).foregroundStyle(Color.primary.opacity(0.76)).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func warning(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .font(.callout).fixedSize(horizontal: false, vertical: true).foregroundStyle(.primary)
    }

    private func icon(_ mode: PrompterDestination) -> String {
        switch mode {
        case .window: "macbook"
        case .overlay: "rectangle.on.rectangle"
        case .browser: "iphone.gen3"
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Script").font(.headline)
                Spacer()
                if let shot = director.shot, shot.hasLines, session.draft.isEmpty {
                    Button("Copy shot lines") { session.draft = shot.line }.buttonStyle(.link)
                }
                Button("Markers") { dialog.showMarkers.toggle() }.buttonStyle(.link)
                    .popover(isPresented: $dialog.showMarkers, arrowEdge: .leading) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Put each marker on its own line.").font(.headline)
                            Text("[SCRIPT]   Read the following lines. This is the default.")
                            Text("[CUE]   Speak freely from a talking point. Read the next scripted line to resume or press Next.")
                            Text("[PAUSE]   Wait for Resume on the Mac.")
                        }.frame(width: 260, alignment: .leading).fixedSize(horizontal: false, vertical: true).padding()
                    }
            }
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor))
                if session.draft.isEmpty {
                    Text("Paste a script or talking points…").foregroundStyle(.tertiary)
                        .padding(.horizontal, 12).padding(.top, 9)
                }
                TextEditor(text: $session.draft).scrollContentBackground(.hidden)
                    .padding(7).focused($editing)
            }.font(.body).frame(height: 146)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator))
            HStack {
                Text("Kept here until you quit.").foregroundStyle(.secondary)
                Spacer()
                Button("Clear") { session.draft = "" }.buttonStyle(.link).disabled(session.draft.isEmpty)
            }.font(.callout)
        }
    }

    private var appearance: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Reader").font(.headline)
                Spacer()
                Menu("Presets") {
                    Button("Save New Preset…") { dialog.selectedPreset = ""; dialog.newPreset = true }
                    if !session.presetNames.isEmpty {
                        Divider()
                        ForEach(session.presetNames, id: \.self) { name in
                            Button(name) { session.usePreset(name) }
                        }
                        Divider()
                        Menu("Update Preset") {
                            ForEach(session.presetNames, id: \.self) { name in
                                Button(name) { session.savePreset(name, replacing: true) }
                            }
                        }
                        Menu("Delete Preset") {
                            ForEach(session.presetNames, id: \.self) { name in
                                Button(name) { dialog.selectedPreset = name; dialog.deletePreset = true }
                            }
                        }
                    }
                }.fixedSize()
            }
            Stepper(value: $session.layout.size, in: 24...64, step: 2) {
                HStack {
                    Text("Text size")
                    Spacer()
                    Text("\(Int(session.layout.size)) pt").monospacedDigit().foregroundStyle(.secondary)
                }
            }
            Toggle("Mirror for glass", isOn: $session.layout.mirrored)
                .help("Leave off for a phone on a tripod. Turn on to read through a beamsplitter.")
                .toggleStyle(.switch)
        }
    }
}

private struct BrowserAddress: View {
    @ObservedObject var web: PrompterWeb

    var body: some View {
        VStack(spacing: 8) {
            if !web.connected, let url = web.url {
                if let qr = web.qrCode {
                    Image(nsImage: qr).interpolation(.none).resizable().scaledToFit()
                        .frame(width: 174, height: 174).accessibilityLabel("Scan to open the prompter")
                }
                Text(url.absoluteString).font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled).lineLimit(1).minimumScaleFactor(0.78)
                Text("Scan on the same Wi-Fi. Keep the page visible during the take.")
                    .font(.callout).foregroundStyle(Color.primary.opacity(0.76))
            }
            Label(web.status, systemImage: web.connected ? "checkmark.circle.fill" : "wifi")
                .font(.callout).foregroundStyle(web.connected ? Color.green : Color.secondary)
        }.frame(maxWidth: .infinity).multilineTextAlignment(.center)
    }
}

private struct PrompterTransport: View {
    @ObservedObject var session: PrompterSession
    @ObservedObject var web: PrompterWeb
    let frame: PrompterFrame

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text(sectionTitle).font(.headline)
                Spacer()
                if session.followsShots {
                    Text("Follows takes").font(.callout).foregroundStyle(Color.primary.opacity(0.76))
                } else {
                    Text("\(session.section) of \(session.count)").foregroundStyle(.secondary).monospacedDigit()
                }
            }
            if frame.kind == "script" && frame.words.count > 1 {
                HStack(spacing: 8) {
                    Button { session.step(-1) } label: {
                        Label("Previous word", systemImage: "chevron.left")
                    }.disabled(frame.index == 0).help("Previous word")
                    Slider(value: Binding(get: { Double(frame.index) },
                                          set: { session.step(Int($0.rounded()) - (session.frame?.index ?? 0)) }),
                           in: 0...Double(frame.words.count - 1))
                        .accessibilityLabel("Word position")
                    Button { session.step(1) } label: {
                        Label("Next word", systemImage: "chevron.right")
                    }.disabled(frame.index == frame.words.count - 1).help("Next word")
                }.labelStyle(.iconOnly)
            }
            HStack(spacing: 10) {
                if !session.followsShots {
                    Button { session.previous() } label: {
                        Label("Previous section", systemImage: "backward.end.fill").labelStyle(.iconOnly)
                    }.help("Previous section")
                }
                Button {
                    if frame.paused { session.play() } else { session.pause() }
                } label: {
                    Label(frame.paused ? (frame.kind == "pause" || session.hasPlayed ? "Resume" : "Play") : "Pause",
                          systemImage: frame.paused ? "play.fill" : "pause.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(frame.kind == "end" || session.needsMicChoice || (session.destination == .browser && !web.connected))
                if session.followsShots {
                    Button("Restart") { session.restart() }
                } else {
                    Button { session.next() } label: {
                        Label("Next section", systemImage: "forward.end.fill").labelStyle(.iconOnly)
                    }.help("Next section").disabled(frame.kind == "pause" || frame.kind == "end")
                }
            }.controlSize(.large)
            if !session.followsShots { Button("Restart") { session.restart() }.buttonStyle(.link) }
        }
    }

    private var sectionTitle: String {
        switch frame.kind {
        case "pause": return "Press Resume"
        case "end": return "End of script"
        case "cue": return "Talking point"
        default: return frame.paused ? (session.hasPlayed ? "Paused" : "Ready") :
            session.followsVoice ? "Following voice" : "Scrolling"
        }
    }
}

private struct PrompterAudio: View {
    @ObservedObject var session: PrompterSession
    @ObservedObject var speech: PrompterSpeech
    @StateObject private var devices = PrompterMicrophones()

    private var playing: Bool { session.frame?.paused == false }
    private var missing: Bool {
        !session.microphoneID.isEmpty && !devices.inputs.contains { $0.uniqueID == session.microphoneID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Toggle("Follow my voice", isOn: Binding(get: { session.followsVoice }, set: session.followVoice))
                    .toggleStyle(.switch).disabled(session.localOnly || playing)
                Spacer()
                Button(session.testing ? "Stop test" : "Test mic") {
                    if session.testing { session.stopTest() } else { session.testMic() }
                }.disabled(session.localOnly || playing || (missing && !session.testing))
            }
            if !session.localOnly && (session.followsVoice || session.models.downloading != nil) {
                PrompterIntelligencePicker(session: session, models: session.models, hybrid: session.hybrid)
            }
            HStack {
                Picker("Microphone", selection: $session.microphoneID) {
                    Text("System input").tag("")
                    if missing { Text("Saved mic unavailable").tag(session.microphoneID) }
                    ForEach(devices.inputs, id: \.uniqueID) { input in Text(input.localizedName).tag(input.uniqueID) }
                }.lineLimit(1)
                Button { refresh() } label: {
                    Label("Refresh inputs", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                }.help("Refresh microphone list")
            }
            .disabled(session.localOnly || playing || speech.active)
            if speech.active {
                ProgressView(value: speech.level, total: 1).progressViewStyle(.linear)
                    .accessibilityLabel("Microphone level")
            }
            Group {
                if session.localOnly {
                    Text("Microphone and phone display are off in demo.")
                } else if speech.active {
                    Text(speech.status)
                } else if session.needsMicChoice || missing {
                    Text("Reconnect the mic or select another input.")
                    HStack {
                        if session.needsMicChoice && !missing {
                            Button("Retry voice") { session.followVoice(true) }
                        }
                        if session.needsMicChoice || session.followsVoice {
                            Button("Use timer") { session.followVoice(false) }.disabled(playing)
                        }
                    }
                } else if playing {
                    Text("Pause to change the microphone.")
                } else if session.followsVoice {
                    Text("Follows English speech on this Mac. First use may need a language download.")
                }
            }.font(.callout).foregroundStyle(Color.primary.opacity(0.76))
        }
        .onAppear { refresh() }
        .onChange(of: session.localOnly) { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)
            .receive(on: RunLoop.main)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)
            .receive(on: RunLoop.main)) { _ in refresh() }
    }

    private func refresh() {
        if !session.localOnly { devices.inputs = PrompterSpeech.microphones() }
    }
}
