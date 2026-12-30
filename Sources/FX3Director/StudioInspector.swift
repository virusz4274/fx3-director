import SwiftUI

struct StudioInspector: View {
    @ObservedObject var d: Director
    @ObservedObject var camera: Camera
    @ObservedObject var obs: OBS
    @ObservedObject var ui: UIState
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(spacing: 0) {
            Picker("Inspector", selection: $ui.section) {
                ForEach(InspectorSection.allCases) { section in
                    Text(section.rawValue).tag(section)
                }
            }
            .labelsHidden().pickerStyle(.segmented).controlSize(.large).padding(14)
            ScrollViewReader { scroll in
                ScrollView {
                    content
                }.id(ui.section)
                .onChange(of: ui.notesRequest) {
                    scroll.scrollTo("notes", anchor: .top)
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor).opacity(reduceTransparency || contrast == .increased ? 1 : 0.78))
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch ui.section {
            case .studio:
                studio
            case .lights:
                StudioLightsRow(lighting: d.lighting, locked: d.editsLocked || d.busy != nil,
                                address: $ui.wledAddress)
            case .director:
                DirectionTools(d: d, camera: camera, advisor: d.advisor, ui: ui)
            case .output:
                output
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 18)
    }

    @ViewBuilder private var studio: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Studio").font(.title2.bold())
            StudioProfile(lighting: d.lighting, show: { ui.showLibrary = true })
                .disabled(d.libraryLocked)
        }
        Divider()
        VStack(alignment: .leading, spacing: 6) {
            Text(camera.source.rawValue).font(.headline)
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
            Text("The look affects preview and managed OBS output. The camera original stays unchanged.")
                .font(.callout).foregroundStyle(Color.primary.opacity(0.76))
        }
        Divider()
        SetsRow(d: d, sets: d.sets, obs: obs, camera: camera)
    }

    @ViewBuilder private var output: some View {
        Text("Output").font(.title2.bold())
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
        VStack(alignment: .leading, spacing: 10) {
            Text("Video cleanup").font(.headline)
            Text("Make a separate copy of a Mac video. Camera originals stay on the card.")
                .font(.callout).foregroundStyle(Color.primary.opacity(0.76))
            CleanRow(c: d.cleaner, folder: d.obs.folder)
        }
    }
}

private struct StudioProfile: View {
    @ObservedObject var lighting: StudioLighting
    let show: () -> Void
    var body: some View {
        Button(action: show) {
            HStack {
                Label(lighting.activeProfile.name, systemImage: "camera.aperture").lineLimit(1)
                Spacer()
                Text("Scenes & profiles…")
            }.contentShape(Rectangle())
        }.buttonStyle(.link)
    }
}

private struct DirectionTools: View {
    @ObservedObject var d: Director
    @ObservedObject var camera: Camera
    @ObservedObject var advisor: StudioAdvisor
    @ObservedObject var ui: UIState

    private var off: Bool { !advisor.offline && advisor.providerID.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Director").font(.title2.bold())
                Spacer()
                AdvisorMenu(advisor: advisor)
            }
            if off {
                Text("Choose an AI provider and sharing permissions for direction or script help. Timed takes work with AI off.")
                    .font(.callout).foregroundStyle(Color.primary.opacity(0.76))
            }
            Toggle("Listen for “Director”", isOn: $d.listening).disabled(StudioStorage.offline)
            Toggle("Speak notes", isOn: $d.speak)
            HearingLine(d: d, l: d.listener, big: false)
            Toggle("Tell me when the light changes", isOn: $d.watchLight)
                .help("Also requires sharing stills and automatic lighting advice in the provider menu.")
            HStack {
                TextField(d.directing ? "Reply to the Director" : "Describe a look", text: $ui.ask)
                    .textFieldStyle(.roundedBorder).onSubmit { send() }
                Button(d.directing ? "Reply" : "Set the look") { send() }
                    .disabled(d.directing ? ui.ask.isEmpty : off || d.busy != nil || d.editsLocked)
            }
            Button("Direct me") { d.directMe() }
                .disabled(off || d.busy != nil || d.editsLocked || (!camera.isReady && camera.wantsLiveView))
        }
        Divider()
        VStack(alignment: .leading, spacing: 8) {
            Text("Script").font(.headline)
            TextField("What are you making?", text: $d.brief, axis: .vertical)
                .lineLimit(2...5).textFieldStyle(.roundedBorder)
            Button(d.script == nil ? "Write the script" : "Write a new script") { d.writeScript() }
                .disabled(off || d.brief.isEmpty || d.busy != nil || (camera.demo && d.persists))
            if let script = d.script {
                Text(script.title).font(.headline).padding(.top, 6)
                ScrollViewReader { scroll in
                    ScrollView {
                        VStack(spacing: 4) {
                            ForEach(Array(script.shots.enumerated()), id: \.element.id) { index, shot in
                                shotRow(shot, index: index).id(index)
                            }
                        }
                    }
                    .frame(height: min(225, CGFloat(script.shots.count * 58)))
                    .onAppear { scroll.scrollTo(d.shotIndex) }
                    .onChange(of: d.shotIndex) { scroll.scrollTo(d.shotIndex) }
                }
            }
            Button("Run this shot") { d.runShot() }
                .disabled(off || d.busy != nil || camera.busy || !camera.isReady || !d.canStartTake)
                .help("Use the Director to set up and review the take when preview frames are available.")
        }
        Divider()
        Text("Notes").font(.headline).id("notes")
        if d.notes.isEmpty {
            Text("Camera updates, take details and replies appear here.")
                .foregroundStyle(Color.primary.opacity(0.76))
        }
        ForEach(d.notes.reversed()) { note in
            Text(note.text).font(note.kind == .change ? .callout : .body)
                .foregroundStyle(note.kind == .problem ? Color.orange : Color.primary)
                .frame(maxWidth: .infinity, alignment: note.kind == .you ? .trailing : .leading)
                .textSelection(.enabled)
        }
    }

    private func send() {
        let text = ui.ask.trimmingCharacters(in: .whitespacesAndNewlines)
        if d.directing {
            guard !text.isEmpty else { return }
            d.answer(text)
        } else {
            guard !off, d.busy == nil, !d.editsLocked else { return }
            d.setLook(text.isEmpty ? nil : text)
        }
        ui.ask = ""
    }

    private func shotRow(_ shot: Shot, index: Int) -> some View {
        let selected = index == d.shotIndex
        return Button { d.shotIndex = index } label: {
            HStack(alignment: .top) {
                Image(systemName: shot.good ? "checkmark.circle.fill" : selected ? "circle.inset.filled" : "circle")
                    .foregroundStyle(shot.good ? Color.green : selected ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(shot.title).fontWeight(.medium)
                    Text(shot.framing).font(.caption).foregroundStyle(Color.primary.opacity(0.76)).lineLimit(selected ? 4 : 1)
                }
                Spacer()
                Text(shot.takes > 0 ? "\(shot.takes)×" : "\(shot.seconds)s").font(.caption.monospacedDigit())
            }
            .padding(8).contentShape(Rectangle())
            .background(selected ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain).disabled(d.busy != nil)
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
            Picker("Format", selection: Binding(get: { obs.format }, set: { d.choose($0) })) { ForEach(Format.allCases) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.menu).disabled(d.editsLocked || d.busy != nil)
            switch obs.state {
            case .ready:
                HStack {
                    Label("OBS connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    Spacer()
                    if !obs.active && obs.format != .live {
                        Button("Set up inputs") { d.connectOBS() }.disabled(d.busy != nil || d.editsLocked)
                    }
                    if obs.format == .live || obs.streaming {
                        let choice = obs.streamConfirmation
                        Button(obs.streaming ? "End stream" : "Go live") { dialog.choice = choice }
                            .disabled(choice == nil || d.busy != nil || obs.commandInFlight || (!obs.streaming && d.editsLocked))
                    }
                }.font(.callout)
                if !obs.active && obs.format == .live {
                    Button("Set up inputs") { d.connectOBS() }.disabled(d.busy != nil || d.editsLocked)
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
                Button("Connect and set up OBS") { d.connectOBS() }.disabled(d.busy != nil || d.camera.recording)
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
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Clean up skin in new OBS videos", isOn: $c.auto).help("Makes a cleaned copy after each video or reel. Calls and streams are cleaned only when you choose them.")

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
