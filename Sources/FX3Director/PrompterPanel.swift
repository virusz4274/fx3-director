import SwiftUI
import AVFoundation

private final class PrompterDialog: ObservableObject {
    @Published var showMarkers = false
    @Published var selectedPreset = ""
    @Published var newPreset = false
    @Published var deletePreset = false
}

private final class PrompterMicrophones: ObservableObject {
    @Published var inputs: [AVCaptureDevice] = []
}

struct PrompterPanel: View {
    @ObservedObject var session: PrompterSession
    @ObservedObject var director: Director
    @Binding var showShotLines: Bool
    let hasPreview: Bool
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var dialog = PrompterDialog()
    @FocusState private var editing: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if session.setup != nil && !session.active {
                    Button { session.choose(nil) } label: {
                        Label("Back", systemImage: "chevron.left").labelStyle(.iconOnly)
                    }.help("Back to prompter options")
                }
                Text("Prompter").font(.title2.bold())
                Spacer()
                Button("Studio") { close() }.help("Return to the studio inspector")
            }.padding(.horizontal, 16).frame(height: 56)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let destination = session.destination, let frame = session.frame {
                        Label(destination.rawValue, systemImage: icon(destination))
                            .font(.headline).foregroundStyle(.secondary)
                        if destination == .browser {
                            BrowserAddress(web: session.web)
                        }
                        PrompterTransport(session: session, web: session.web, frame: frame)
                        Divider()
                        appearance
                        PrompterAudio(session: session, speech: session.speech)
                        if destination == .window {
                            Text("In the reader window use Space to pause or play, ↑ and ↓ for words, and ← and → for sections.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    } else if let setup = session.setup {
                        if setup == .browser {
                            Label("Browser", systemImage: icon(setup)).font(.headline)
                            Text("Anyone on your local network can open the reader while it’s available. Use trusted Wi-Fi.")
                                .font(.callout).foregroundStyle(.secondary)
                        } else {
                            Picker("Mac view", selection: Binding(get: { setup }, set: { session.choose($0) })) {
                                Text("Window").tag(PrompterDestination.window)
                                Text("Camera overlay").tag(PrompterDestination.overlay)
                            }.pickerStyle(.segmented).labelsHidden()
                        }
                        editor
                        Divider()
                        appearance
                        PrompterAudio(session: session, speech: session.speech)
                    } else {
                        automaticShots
                        Divider()
                        Text("Read a separate script").font(.headline)
                        choice(.window, name: "Mac", note: "Reader window or camera overlay")
                        choice(.browser, name: "Browser", note: "Phone or tablet on the same Wi-Fi")
                            .disabled(session.localOnly)
                        Text(session.localOnly ? "Leave demo to use a microphone or share on the network." :
                            "Paste text or copy shot lines. Press Play or use Follow my voice.")
                            .font(.callout).foregroundStyle(Color.primary.opacity(0.76))
                    }
                    if let message = session.settingsProblem { warning(message) }
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            }.id(session.destination?.rawValue ?? (session.setup == nil ? "choose" : "setup"))
            if session.setup != nil {
                Divider()
                VStack(spacing: 10) {
                    if let problem = session.problem { warning(problem) }
                    if session.active {
                        Button { session.end() } label: {
                            Text("End Prompter").frame(maxWidth: .infinity)
                        }.controlSize(.large).help("Stop prompting and return to setup. Recording is unaffected.")
                    } else {
                        Button {
                            editing = false
                            session.start()
                        } label: {
                            Text("Start Prompter").frame(maxWidth: .infinity)
                        }.controlSize(.large).buttonStyle(.borderedProminent)
                            .disabled(session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }.padding(14)
            }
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

    private var automaticShots: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Automatic shot lines", isOn: $showShotLines)
                .font(.headline).toggleStyle(.switch)
            if let script = director.script, !script.shots.isEmpty {
                Picker("Shot", selection: $director.shotIndex) {
                    ForEach(Array(script.shots.enumerated()), id: \.element.id) { index, shot in
                        Text("\(index + 1). \(shot.title)").tag(index)
                    }
                }.lineLimit(1).disabled(director.busy != nil)
            }
            Group {
                if !showShotLines {
                    Text("Turn on to show the selected shot’s lines over the preview.")
                } else if director.shot == nil {
                    Text("When you have a script in Director, choose a shot and record. Its lines appear over the preview.")
                } else if director.shot?.hasLines != true {
                    Text("This shot has no lines. Choose a shot with dialogue.")
                } else if !hasPreview {
                    Text("Connect a camera or choose an HDMI input to see your lines.")
                } else if reduceMotion {
                    Text("Reduce Motion is on. Scroll the lines over the preview by hand.")
                } else {
                    Text("Your lines scroll when recording starts.")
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

    private func choice(_ mode: PrompterDestination, name: String, note: String) -> some View {
        Button { session.choose(mode) } label: {
            HStack(spacing: 12) {
                Image(systemName: icon(mode)).font(.title).foregroundStyle(Color.accentColor).frame(width: 32)
                VStack(alignment: .leading, spacing: 4) {
                    Text(name).font(.headline)
                    Text(note).font(.callout).foregroundStyle(Color.primary.opacity(0.76))
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .padding(14).frame(maxWidth: .infinity, minHeight: 76, alignment: .leading)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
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
            if let url = web.url {
                if !web.connected, let qr = web.qrCode {
                    Image(nsImage: qr).interpolation(.none).resizable().scaledToFit()
                        .frame(width: 174, height: 174).accessibilityLabel("Scan to open the prompter")
                }
                Text(url.absoluteString).font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled).lineLimit(1).minimumScaleFactor(0.78)
                if !web.connected {
                    Text("Scan on the same Wi-Fi. Check the phone’s screen timeout before mounting it.")
                        .font(.callout).foregroundStyle(.secondary)
                }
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
                Text("\(session.section) of \(session.count)").foregroundStyle(.secondary).monospacedDigit()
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
                Button { session.previous() } label: {
                    Label("Previous section", systemImage: "backward.end.fill").labelStyle(.iconOnly)
                }.help("Previous section")
                Button {
                    if frame.paused { session.play() } else { session.pause() }
                } label: {
                    Label(frame.paused ? (frame.kind == "pause" || session.hasPlayed ? "Resume" : "Play") : "Pause",
                          systemImage: frame.paused ? "play.fill" : "pause.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(frame.kind == "end" || (session.destination == .browser && !web.connected))
                Button { session.next() } label: {
                    Label("Next section", systemImage: "forward.end.fill").labelStyle(.iconOnly)
                }.help("Next section").disabled(frame.kind == "pause" || frame.kind == "end")
            }.controlSize(.large)
            Button("Restart") { session.restart() }.buttonStyle(.link)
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

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            Toggle("Follow my voice", isOn: Binding(get: { session.followsVoice }, set: session.followVoice))
                .toggleStyle(.switch)
                .disabled(session.localOnly || session.frame?.paused == false)
            if session.followsVoice {
                microphone
                if speech.active {
                    ProgressView(value: speech.level, total: 1).progressViewStyle(.linear)
                        .accessibilityLabel("Microphone level")
                    Text(speech.status).font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("English on this Mac. The first use may need a language download.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else {
                Text(session.localOnly ? "Voice tracking is unavailable in demo." :
                    "Play scrolls at a steady pace. Use the arrows or slider to move by hand.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var microphone: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Microphone", selection: $session.microphoneID) {
                    Text("System input").tag("")
                    if !session.microphoneID.isEmpty && !devices.inputs.contains(where: { $0.uniqueID == session.microphoneID }) {
                        Text("Saved mic unavailable").tag(session.microphoneID)
                    }
                    ForEach(devices.inputs, id: \.uniqueID) { input in Text(input.localizedName).tag(input.uniqueID) }
                }.labelsHidden().disabled(speech.active)
                Button { refresh() } label: {
                    Label("Refresh inputs", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                }.disabled(speech.active).help("Refresh microphone list")
            }
            if session.testing || !speech.active {
                Button(session.testing ? "Stop Test" : "Test Microphone") {
                    if session.testing { session.stopTest() } else { session.testMic() }
                }
            }
        }
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)
            .receive(on: RunLoop.main)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)
            .receive(on: RunLoop.main)) { _ in refresh() }
    }

    private func refresh() {
        if !session.localOnly { devices.inputs = PrompterSpeech.microphones() }
    }
}
