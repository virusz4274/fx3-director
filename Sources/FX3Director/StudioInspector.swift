import SwiftUI

struct StudioInspector: View {
    @ObservedObject var d: Director
    @ObservedObject var camera: Camera
    @ObservedObject var obs: OBS
    @ObservedObject var ui: UIState
    let prompter: PrompterSession
    let hasPreview: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(spacing: 0) {
            Picker("Inspector", selection: $ui.section) {
                // Keep the tab order independent of the keyboard shortcuts in the View menu.
                ForEach([InspectorSection.studio, .lights, .director, .prompter, .output]) { section in
                    Text(section.rawValue).tag(section)
                }
            }
            .labelsHidden().pickerStyle(.segmented).controlSize(.large)
            .padding(.horizontal, 16).padding(.vertical, 14)
            switch ui.section {
            case .studio:
                settingsPane { studio }
            case .lights:
                settingsPane {
                    if camera.demo && !d.lighting.demo {
                        Text("Leave the camera demo to manage saved lights.").font(.callout)
                    }
                    StudioLightsRow(lighting: d.lighting, locked: d.editsLocked || d.busy != nil,
                                    address: $ui.wledAddress)
                        .disabled(camera.demo && !d.lighting.demo)
                }
            case .director:
                settingsPane { DirectionTools(d: d, camera: camera, advisor: d.advisor, ui: ui) }
            case .output:
                settingsPane { output }
            case .prompter:
                PrompterPanel(session: prompter, director: d, showShotLines: $ui.prompter, hasPreview: hasPreview)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor).opacity(reduceTransparency || contrast == .increased ? 1 : 0.78))
    }

    private func settingsPane<Content: View>(@ViewBuilder content: @escaping () -> Content) -> some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 16, content: content)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 18)
            }
            .onChange(of: ui.notesRequest) {
                scroll.scrollTo("notes", anchor: .top)
            }
        }
    }

    @ViewBuilder private var studio: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Studio").font(.title2.bold()).frame(minHeight: 24)
            StudioProfile(lighting: d.lighting, library: d.sceneLibrary, ui: ui)
                .disabled(d.libraryLocked)
            MCPIndicator { ui.showAssistants = true }
        }
        Divider()
        VStack(alignment: .leading, spacing: 6) {
            Text(camera.source.rawValue).font(.headline)
            if camera.source.id != "gphoto" && (!camera.demo || !d.persists) {
                CameraAIControl(lighting: d.lighting, source: camera.source.id)
            }
            if camera.isReady {
                Text(d.editsLocked ? "Camera settings are locked." : "Changes apply immediately.")
                    .font(.callout).foregroundStyle(Color.primary.opacity(0.76))
                ForEach(camera.settings) { field in
                    CameraControl(field: field, director: d, inline: true)
                }
                if camera.settings.contains(where: { $0.key == "kelvin" && $0.choices.isEmpty }),
                   camera.settings.contains(where: { $0.key == "whiteBalance" && $0.choices.contains("Kelvin") && $0.value != "Kelvin" }) {
                    Text("Choose Kelvin under White balance to adjust temperature.")
                        .font(.callout).foregroundStyle(Color.primary.opacity(0.76))
                }
            } else {
                Text("Connect the camera in standby to see settings. You can set up lights independently.")
                    .foregroundStyle(Color.primary.opacity(0.76))
            }
        }
        Divider()
        VStack(alignment: .leading, spacing: 8) {
            Text("Monitor colour").font(.headline)
            GradeRow(d: d, frames: d.frames).disabled(d.editsLocked || d.busy != nil)
            if let problem = d.colourProblem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                Button("Replace unreadable settings…") { ui.colourReplacement = camera.source }
                    .disabled(d.editsLocked || d.busy != nil)
                    .confirmationDialog("Save current monitor values in place of the unreadable settings?",
                        isPresented: Binding(get: { ui.colourReplacement != nil }, set: { if !$0 { ui.colourReplacement = nil } }),
                        titleVisibility: .visible, presenting: ui.colourReplacement) { source in
                        Button("Replace settings", role: .destructive) { d.replaceUnreadableColour(for: source) }
                        Button("Cancel", role: .cancel) {}
                    }
            }
            Text("The look affects preview and managed OBS output. The camera original stays unchanged.")
                .font(.callout).foregroundStyle(Color.primary.opacity(0.76))
        }
        Divider()
        SetsRow(d: d, sets: d.sets, obs: obs, camera: camera)
    }

    @ViewBuilder private var output: some View {
        Text("Output").font(.title2.bold()).frame(minHeight: 24)
        VStack(alignment: .leading, spacing: 8) {
            Label("OBS Studio", systemImage: "desktopcomputer").font(.headline)
            if camera.demo || StudioStorage.offline {
                Text("OBS setup is unavailable in demo mode. Simulated takes don’t save a video.")
                    .foregroundStyle(Color.primary.opacity(0.76))
            } else {
                Text(obs.isReady ? "Verify the scene, input and sound in OBS before recording." :
                    "Setup may enable remote control in OBS and leave it on. It opens OBS, selects the Director profile and scenes, and may start the virtual camera.")
                    .foregroundStyle(Color.primary.opacity(0.76))
                if !obs.isReady && camera.prefersOBS {
                    Text("With \(camera.source.rawValue), connecting OBS switches recording to OBS.")
                        .font(.callout)
                }
                OBSRow(d: d, obs: obs)
            }
        }
        Divider()
        CleanRow(c: d.cleaner, folder: d.obs.folder)
    }
}

private struct CameraAIControl: View {
    @ObservedObject var lighting: StudioLighting
    let source: String

    var body: some View {
        Toggle("Allow AI adjustments", isOn: Binding(
            get: { lighting.cameraAIEnabled(source) },
            set: { lighting.setCameraAI($0, sourceID: source) }))
            .font(.callout)
            .disabled(!lighting.canToggleCameraAI(source))
            .help("Let the Director change camera settings when you ask for a look or direction. Manual controls stay available.")
        if let problem = lighting.profileFreshnessProblem {
            Label(problem, systemImage: "exclamationmark.triangle").font(.callout)
        }
    }
}

private struct StudioProfile: View {
    @ObservedObject var lighting: StudioLighting
    @ObservedObject var library: SceneLibrary
    let ui: UIState

    var body: some View {
        Button { ui.openLibrary() } label: {
            HStack {
                Label(lighting.activeProfile.name, systemImage: "camera.aperture").lineLimit(1)
                Spacer()
                Text("Scenes & profiles…").fixedSize()
            }.contentShape(Rectangle())
        }.buttonStyle(.link)
        HStack {
            Button("Save this setup…") { ui.openLibrary(.save) }
                .disabled(library.problem != nil || lighting.reconnectingSavedLights)
            if let scene = library.lastSetup {
                Button("Review last setup…") { ui.openLibrary(.reviewLast) }
                    .help("Review “\(scene.recipe.name)” before applying changes")
            }
        }.padding(.vertical, 3)
        ReconnectSavedLightsButton(lighting: lighting, locked: false)
        if (lighting.reconnectingSavedLights || lighting.offlineSavedLightCount > 0), !lighting.status.isEmpty {
            Text(lighting.status).font(.callout).fixedSize(horizontal: false, vertical: true)
        } else if !lighting.reconnectingSavedLights && lighting.offlineSavedLightCount == 0 {
            let count = Set(lighting.endpoints.map(\.id.device)).count
            if count > 0 {
                Button { ui.show(.lights) } label: {
                    Label(count == 1 ? "1 light connected" : "\(count) lights connected", systemImage: "lightbulb")
                }.buttonStyle(.link).font(.callout)
            }
        }
    }
}

private struct DirectionTools: View {
    @ObservedObject var d: Director
    @ObservedObject var camera: Camera
    @ObservedObject var advisor: StudioAdvisor
    @ObservedObject var ui: UIState
    @ScaledMetric private var shotRowHeight: CGFloat = 48
    private let shotSpacing: CGFloat = 4

    private var needsDirectionSetup: Bool { advisor.setupIssue(for: .direction) != nil }
    private var canDirect: Bool {
        !needsDirectionSetup && d.busy == nil && !d.editsLocked && d.frames.graded != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            AdvisorMenu(advisor: advisor, director: d)
            HearingLine(d: d, l: d.listener, big: false)
            TextField(d.directing ? "Reply to the Director" : "Describe a look", text: $ui.ask)
                .textFieldStyle(.roundedBorder).onSubmit { send() }
            // A paused preview can expire without another frame arriving.
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        action(d.directing ? "Reply" : "Set the look") { send() }
                            .disabled(d.directing ? ui.ask.isEmpty : !canDirect)
                        action("Direct me") { d.directMe() }
                            .disabled(!canDirect)
                    }
                    if !needsDirectionSetup && d.busy == nil && !d.editsLocked && d.frames.graded == nil {
                        Text("Direction needs a live preview. Connect a camera or choose an HDMI input in Monitor.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        Divider()
        VStack(alignment: .leading, spacing: 8) {
            Text("Script").font(.headline)
            if let problem = d.scriptProblem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            TextField("What are you making?", text: $d.brief, axis: .vertical)
                .lineLimit(2...5).textFieldStyle(.roundedBorder)
                .help(camera.demo || !d.persists ? "Demo changes are temporary." :
                    "The brief stays in this session. The generated script and your progress are saved on this Mac.")
            if let script = d.script {
                writeScript
                Toggle("Automatic shot lines", isOn: $ui.prompter).disabled(d.prompting)
                    .help("Show the selected shot over the preview and scroll its lines when you record.")
                Text(script.title).font(.headline).padding(.top, 6)
                ScrollViewReader { scroll in
                    let rows = CGFloat(min(4, script.shots.count))
                    ScrollView {
                        VStack(spacing: shotSpacing) {
                            ForEach(Array(script.shots.enumerated()), id: \.element.id) { index, shot in
                                shotRow(shot, index: index).id(index)
                            }
                        }
                    }
                    .frame(height: rows * shotRowHeight + max(0, rows - 1) * shotSpacing)
                    .onAppear { scroll.scrollTo(d.shotIndex) }
                    .onChange(of: d.shot) { scroll.scrollTo(d.shotIndex) }
                }
                runShot
            } else {
                HStack(spacing: 8) {
                    writeScript
                    runShot
                }
            }
        }
        Divider()
        VStack(alignment: .leading, spacing: 8) {
            Text("Notes").font(.headline).id("notes")
            if d.notes.isEmpty {
                Text("Camera updates, take details and replies appear here.")
                    .foregroundStyle(Color.primary.opacity(0.76))
            }
            ForEach(d.notes.reversed()) { note in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if note.kind == .problem {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            .accessibilityLabel("Warning")
                    }
                    Text(note.text).font(note.kind == .change ? .callout : .body)
                }
                    .frame(maxWidth: .infinity, alignment: note.kind == .you ? .trailing : .leading)
                    .textSelection(.enabled)
            }
        }
    }

    private func action(_ title: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Text(title).frame(maxWidth: .infinity)
        }
    }

    private var writeScript: some View {
        action(d.script == nil ? "Write the script" : "Write a new script") {
            if let script = d.script { ui.replacingScript = script }
            else { d.writeScript() }
        }
        .disabled(advisor.setupIssue(for: .script) != nil || d.scriptUnreadable || d.brief.isEmpty || d.busy != nil || d.editsLocked || (camera.demo && d.persists))
        .confirmationDialog("Replace the saved script and shot progress?",
            isPresented: Binding(get: { ui.replacingScript != nil }, set: { if !$0 { ui.replacingScript = nil } }),
            titleVisibility: .visible, presenting: ui.replacingScript) { script in
            Button("Write and replace", role: .destructive) { d.writeScript(replacing: script) }
            Button("Cancel", role: .cancel) {}
        } message: { script in
            Text("The new script will replace “\(script.title)”, including take counts and keep marks. Recordings and individual take logs stay in place.")
        }
    }

    private var runShot: some View {
        action("Run this shot") { d.runShot() }
            .disabled(needsDirectionSetup || d.busy != nil || camera.busy || !camera.isReady || !d.canStartTake)
            .help("Use the Director to set up and review the take when preview frames are available.")
    }

    private func send() {
        let text = ui.ask.trimmingCharacters(in: .whitespacesAndNewlines)
        if d.directing {
            guard !text.isEmpty else { return }
            d.answer(text)
        } else {
            guard canDirect else { return }
            d.setLook(text.isEmpty ? nil : text)
        }
        ui.ask = ""
    }

    private func shotRow(_ shot: Shot, index: Int) -> some View {
        let selected = index == d.shotIndex
        return Button { d.shotIndex = index } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: shot.good ? "checkmark.circle.fill" : selected ? "circle.inset.filled" : "circle")
                    .foregroundStyle(shot.good ? Color.green : selected ? Color.accentColor : Color.secondary)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(shot.title).fontWeight(.medium).lineLimit(selected ? 3 : 1)
                    Text(shot.framing).font(.caption).foregroundStyle(Color.primary.opacity(0.76)).lineLimit(selected ? 4 : 1)
                }
                Spacer(minLength: 0)
                Text(shot.takes > 0 ? "\(shot.takes)×" : "\(shot.seconds)s")
                    .font(.caption.monospacedDigit()).fixedSize().padding(.trailing, 8)
            }
            .padding(8).frame(minHeight: shotRowHeight).contentShape(Rectangle())
            .background(selected ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain).disabled(d.busy != nil)
        .help([shot.title, shot.framing].filter { !$0.isEmpty }.joined(separator: "\n"))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private final class StreamDialog: ObservableObject {
    @Published var choice: OBS.StreamConfirmation?
}

struct OBSRow: View {
    @ObservedObject var d: Director
    @ObservedObject var obs: OBS
    @StateObject private var dialog = StreamDialog()
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Format").accessibilityHidden(true)
                Spacer()
                Picker("Format", selection: Binding(get: { obs.format }, set: { d.choose($0) })) { ForEach(Format.allCases) { Text($0.rawValue).tag($0) } }
                    .labelsHidden().pickerStyle(.menu).disabled(d.editsLocked || d.busy != nil)
            }
            switch obs.state {
            case .ready:
                Label {
                    Text("OBS connected")
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }.font(.callout)
                HStack(spacing: 8) {
                    if !obs.active {
                        Button { d.connectOBS() } label: { Text("Set up inputs").frame(maxWidth: .infinity) }
                            .disabled(d.busy != nil || d.editsLocked)
                    }
                    if obs.format == .live || obs.streaming {
                        let choice = obs.streamConfirmation
                        Button { dialog.choice = choice } label: {
                            Text(obs.streaming ? "End stream" : "Go live").frame(maxWidth: .infinity)
                        }.disabled(choice == nil || d.busy != nil || obs.commandInFlight || (!obs.streaming && d.editsLocked))
                    }
                }
                Meters(s: obs.sound, call: obs.format == .call)
                .confirmationDialog(
                    dialog.choice?.ending == true ? "End the live stream?" : "Go live now? People will be able to see and hear you.",
                    isPresented: Binding(get: { dialog.choice != nil }, set: { if !$0 { dialog.choice = nil } }),
                    titleVisibility: .visible, presenting: dialog.choice
                ) { choice in
                    Button(choice.ending ? "End stream" : "Go live") {
                        guard d.busy == nil, choice.ending || !d.editsLocked else {
                            d.say(.problem, "Controls are locked. Check OBS and confirm the stream action again.")
                            return
                        }
                        d.start(choice.ending ? "Ending stream" : "Going live") {
                            try await obs.confirmStream(choice)
                        }
                    }
                }
            case .connecting: Label("Connecting to OBS", systemImage: "record.circle").font(.callout).foregroundStyle(Color.primary.opacity(0.76))
            case .off, .problem:
                if case .problem(let t) = obs.state { Text(t).font(.callout).foregroundStyle(.orange) }
                Button { d.connectOBS() } label: { Text("Connect and set up OBS").frame(maxWidth: .infinity) }
                    .disabled(d.busy != nil || d.camera.recording)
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
            Text(n).font(.caption).foregroundStyle(Color.primary.opacity(0.76)).frame(width: 34, alignment: .leading)
            GeometryReader { g in
                ZStack(alignment: .leading) { Capsule().fill(.quaternary); Capsule().fill(db > -3 ? .red : .green).frame(width: g.size.width * k) }
            }.frame(height: 5)
        }.accessibilityElement().accessibilityLabel("\(n) sound level").accessibilityValue(db > -50 ? "Sound coming in" : "Silent")
    }
}

struct CleanRow: View {
    @ObservedObject var c: CleanQueue
    let folder: URL
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Video cleanup").font(.headline)
                Spacer()
                Button("Clean a video\u{2026}") {
                    let p = NSOpenPanel(); p.allowedContentTypes = [.movie]; p.allowsMultipleSelection = true; p.directoryURL = folder; p.prompt = "Clean"
                    if p.runModal() == .OK { c.add(p.urls) }
                }
            }
            Text("Make a separate copy of a Mac video. Originals stay on the camera or phone.")
                .font(.callout).foregroundStyle(Color.primary.opacity(0.76))
            Toggle("Clean up skin in new OBS videos", isOn: $c.auto).help("Makes a cleaned copy after each video or reel. Calls and streams are cleaned only when you choose them.")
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
        HStack(spacing: 8) {
            Text("Look").accessibilityHidden(true)
            Spacer(minLength: 0)
            Picker("Look", selection: Binding(get: { frames.grade }, set: { g in Task { await d.use(g) } })) { ForEach(Grade.allCases) { Text($0.rawValue).tag($0) } }
                .labelsHidden()
            Button(frames.adjust == .none ? "Correct\u{2026}" : "Corrected\u{2026}") { d.correcting.toggle() }
                .help("Colour correction, or match the colours of any picture")
                .popover(isPresented: $d.correcting, arrowEdge: .trailing) { CorrectView(d: d, frames: frames) }
        }
    }
}

struct HearingLine: View {
    @ObservedObject var d: Director
    @ObservedObject var l: Listener
    let big: Bool
    var body: some View {
        if d.listening && d.prompting {
            Label("Voice commands paused for Prompter", systemImage: "mic.slash")
                .font(.callout).foregroundStyle(Color.primary.opacity(0.76))
        } else if d.listening && !l.isOpen {
            Label("Voice input isn’t ready. Check Notes.", systemImage: "mic.slash")
                .font(.callout).foregroundStyle(Color.primary.opacity(0.76))
        } else if d.listening {
            let idle = big && !l.inCall ? "Or just say it: \u{201C}Done\u{201D}, \u{201C}I can't\u{201D}, or ask me anything" : l.inCall ? "Not listening while you're on a call" : d.isRecording ? "Not listening while you record" : d.directing ? "Listening. Just talk to me." : "Say \u{201C}Director\u{201D}, then what you want"
            Label(l.hearing.isEmpty ? idle : l.hearing, systemImage: l.hearing.isEmpty ? "mic" : "waveform")
                .font(big ? .title3 : .callout).foregroundStyle(l.hearing.isEmpty ? .secondary : .primary).lineLimit(big ? 2 : 1).truncationMode(.head)
                .frame(maxWidth: big ? nil : .infinity, alignment: .leading)
        }
    }
}
