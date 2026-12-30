import SwiftUI

/// A stream, a countdown and a recording are separate events. Mirror the
/// stop priority in Director.toggleRecord(), even for a body-started take.
struct RecordingBarState: Equatable {
    enum Destination { case card, phone, simulation, obs }
    let destination: Destination
    let stopping: Bool
    let canRecord: Bool
    let canTime: Bool
    let canChooseCard: Bool
    let canChooseOBS: Bool
    let cameraStart: Date?
    let obsSeconds: Int?
    let live: Bool
    let unknown: Bool
    private let recorderID: UUID
    private let recordingSince: Date?

    @MainActor init(_ director: Director) {
        let camera = director.camera, obs = director.obs
        stopping = camera.recording || obs.recording
        let useOBS = !camera.recording && (obs.recording || director.targetsOBS)
        destination = useOBS ? .obs : camera.demo ? .simulation : camera.isPhone ? .phone : .card
        recorderID = useOBS ? obs.sessionID : camera.sessionID
        recordingSince = useOBS ? obs.recordingSince : camera.recordingSince

        let available = !director.recorderBusy && !obs.commandInFlight && !camera.busy
        canTime = director.busy == nil && director.countdown == nil && director.canStartTake
        if camera.recording {
            canRecord = available && camera.canRecord
        } else if obs.recording {
            canRecord = available && obs.isReady && !obs.recordingUnknown && obs.recordingSince != nil
        } else {
            canRecord = canTime
        }

        let canChange = !camera.demo && !director.editsLocked && director.busy == nil
        canChooseCard = canChange && !(camera.prefersOBS && obs.isReady)
        canChooseOBS = canChange && obs.isReady
        unknown = director.uncertain
        cameraStart = camera.isReady && !camera.recordingUnknown ? camera.recordingSince : nil
        let validOBS = obs.isReady && !obs.recordingUnknown
        live = validOBS && obs.streaming
        // OBS reports recording time in preference to stream time when both run.
        obsSeconds = validOBS && obs.active ? obs.seconds : nil
    }

    var action: String {
        switch destination {
        case .phone: return stopping ? "Stop phone" : "Record on phone"
        case .card: return stopping ? "Stop camera" : "Record to card"
        case .simulation: return stopping ? "Stop demo" : "Simulate take"
        case .obs: return stopping ? "Stop OBS" : "Record in OBS"
        }
    }

    var timedAction: String { destination == .obs && stopping ? "Mark timed section" : "Timed take" }

    /// A menu can stay open across recorder or take changes. Recheck the same
    /// action against the same session before accepting either input method.
    @MainActor func perform(on director: Director, timed: Bool) {
        let current = RecordingBarState(director)
        guard current.destination == destination, current.stopping == stopping,
              current.recorderID == recorderID, current.recordingSince == recordingSince else { return }
        if timed {
            guard canTime, current.canTime else { return }
            director.runShot(directed: false)
        } else {
            guard canRecord, current.canRecord else { return }
            director.toggleRecord()
        }
    }

    @MainActor func timedHelp(for director: Director) -> String {
        let duration = director.timedShotDuration
        let extra = Director.extraShotSeconds
        let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...1))
        let timing = "\(Director.countdownSeconds)-second countdown, then \(duration.formatted(format)) seconds for the shot plus \(extra) extra seconds (\((duration + Double(extra)).formatted(format)) seconds total). Runs without AI."
        switch destination {
        case .obs: return timing + " OBS keeps recording until you stop it."
        case .simulation: return timing + " No video is saved."
        case .phone: return timing + " The phone stops automatically."
        case .card: return timing + " The camera stops automatically."
        }
    }

    static func timecode(_ seconds: Int) -> String {
        let time = max(0, seconds)
        return String(format: "%02ld:%02ld:%02ld", time / 3600, time / 60 % 60, time % 60)
    }
}

private struct RecordingBarKey: FocusedValueKey {
    typealias Value = RecordingBarState
}

private extension FocusedValues {
    var recordingBar: RecordingBarState? {
        get { self[RecordingBarKey.self] }
        set { self[RecordingBarKey.self] = newValue }
    }
}

/// One set of shortcuts for the foreground studio, independent of bar width.
struct RecordingCommands: Commands {
    @FocusedValue(\.recordingBar) private var state
    @FocusedObject private var director: Director?

    var body: some Commands {
        CommandMenu("Recording") {
            Button(state?.action ?? "Record") { invoke(timed: false) }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(state?.canRecord != true)
            Button(state?.timedAction ?? "Timed take") { invoke(timed: true) }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                .disabled(state?.canTime != true)
        }
    }

    @MainActor private func invoke(timed: Bool) {
        guard let director, let window = NSApp.keyWindow, window.isMainWindow,
              window.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
        state?.perform(on: director, timed: timed)
    }
}

/// Align the clock to the picture whenever both sides fit. At narrow widths
/// keep it between the two button groups without clipping either one.
struct RecordingRow: Layout {
    let gap: CGFloat

    static func clockCenter(width: CGFloat, leading: CGFloat, trailing: CGFloat, clock: CGFloat) -> CGFloat {
        let space = (width - leading - trailing - clock) / 2
        let inset = min(space, 32)
        let left = leading + inset + clock / 2
        let right = width - trailing - inset - clock / 2
        return min(max(width / 2, left), right)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let minimum = sizes.map(\.width).reduce(2 * gap, +)
        let width = proposal.width ?? minimum
        return CGSize(width: width.isFinite ? max(width, minimum) : minimum, height: sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let widths = subviews.map { $0.sizeThatFits(.unspecified).width }
        let x = Self.clockCenter(width: bounds.width, leading: widths[0], trailing: widths[2],
                                 clock: widths[1])
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: .unspecified)
        subviews[1].place(at: CGPoint(x: bounds.minX + x, y: bounds.midY), anchor: .center, proposal: .unspecified)
        subviews[2].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: .unspecified)
    }
}

@MainActor struct RecordingBar: View {
    @ObservedObject var camera: Camera
    @ObservedObject var director: Director
    @ObservedObject var obs: OBS
    let allowShortcuts: Bool
    let showOutput: () -> Void

    var body: some View {
        let state = RecordingBarState(director)
        ViewThatFits(in: .horizontal) {
            row(state, compact: false)
            row(state, compact: true)
            row(state, compact: true, iconOnly: true)
        }
        .controlSize(.large)
        .buttonBorderShape(.capsule)
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .focusedSceneObject(director)
        .focusedSceneValue(\.recordingBar, allowShortcuts ? state : nil)
    }

    private func row(_ state: RecordingBarState, compact: Bool, iconOnly: Bool = false) -> some View {
        RecordingRow(gap: compact ? 10 : 16) {
            HStack(spacing: 10) {
                if !compact && !camera.demo { Text("Destination").font(.callout) }
                destinationMenu(state)
                if !compact && camera.demo {
                    Text("Demo · No video saved").font(.callout).foregroundStyle(Color.primary.opacity(0.75))
                }
            }
            clocks(state, compact: compact)
            HStack(spacing: 10) {
                Button {
                    state.perform(on: director, timed: true)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "timer")
                        if !iconOnly { Text(state.timedAction) }
                    }
                }
                .disabled(!state.canTime)
                .accessibilityLabel(state.timedAction)
                .help(state.timedHelp(for: director))
                .accessibilityHint(state.timedHelp(for: director))
                // System red brightens behind glass. Keep white text readable in both appearances.
                recordButton(state).tint(Color(.sRGB, red: 0.66, green: 0.04, blue: 0.13))
            }
        }
    }

    private func destinationMenu(_ state: RecordingBarState) -> some View {
        let inOBS = state.destination == .obs
        return Menu {
            Button {
                if RecordingBarState(director).canChooseCard { director.preferOBS = false }
            } label: { Label(camera.isPhone ? "Phone" : "Camera card", systemImage: inOBS ? (camera.isPhone ? "iphone" : "sdcard") : "checkmark") }
            .disabled(!state.canChooseCard || !inOBS)
            Button {
                if RecordingBarState(director).canChooseOBS { director.preferOBS = true }
            } label: { Label("OBS", systemImage: inOBS ? "checkmark" : "desktopcomputer") }
            .disabled(!state.canChooseOBS || inOBS)
            Divider()
            Button(obs.isReady ? "Show Output" : "OBS setup…", action: showOutput)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: inOBS ? "desktopcomputer" : camera.isPhone ? "iphone" : "sdcard")
                Text(inOBS ? "OBS" : camera.isPhone ? "Phone" : "Camera card")
                Image(systemName: "chevron.down").font(.caption.bold()).foregroundStyle(.secondary)
            }
        }
        .menuStyle(.button).buttonStyle(.bordered).menuIndicator(.hidden)
        .accessibilityLabel("Recording destination")
        .accessibilityValue(inOBS ? "OBS" : camera.isPhone ? "Phone" : "Camera card")
        .help(camera.demo ? "Demo takes are simulated. No video is saved." : "Choose where to record or open Output to set up OBS.")
    }

    private func clocks(_ state: RecordingBarState, compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let start = state.cameraStart {
                TimelineView(.periodic(from: .now, by: 1)) { tick in
                    let elapsed = RecordingBarState.timecode(Int(tick.date.timeIntervalSince(start)))
                    Text((camera.demo ? "Demo " : camera.isPhone ? "Phone " : "Camera ") + elapsed)
                }
            }
            if let seconds = state.obsSeconds {
                HStack(spacing: 6) {
                    Text((obs.recording ? "OBS " : "Live ") + RecordingBarState.timecode(seconds))
                    if state.live && obs.recording { Text("Live").font(.caption.bold()) }
                }
            }
            if state.cameraStart == nil && state.obsSeconds == nil {
                Text(state.unknown ? "––:––:––" : "00:00:00")
                    .foregroundStyle(.primary)
                    .accessibilityLabel(state.unknown ? "Recorder status unknown" : "No active recording")
            }
        }
        .font((state.cameraStart != nil && state.obsSeconds != nil ? Font.body : compact ? .title3 : .title2).weight(.medium))
        .monospacedDigit()
    }

    @ViewBuilder private func recordButton(_ state: RecordingBarState) -> some View {
        let button = Button {
            state.perform(on: director, timed: false)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: state.stopping ? "stop.fill" : "circle.fill")
                    .frame(width: 14).accessibilityHidden(true)
                Text(state.action)
            }.fontWeight(.semibold).frame(minWidth: 112)
        }
        .disabled(!state.canRecord)
        .help(recordHelp(state))
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            button.buttonStyle(.glassProminent)
        } else {
            button.buttonStyle(.borderedProminent)
        }
        #else
        button.buttonStyle(.borderedProminent)
        #endif
    }

    private func recordHelp(_ state: RecordingBarState) -> String {
        if !state.canRecord {
            if director.recorderBusy || obs.commandInFlight || camera.busy { return "Wait for the current command to finish." }
            if camera.recordingUnknown { return "Check the recording indicator on the camera." }
            if obs.recordingUnknown { return "Check the recording and stream status in OBS." }
            if state.live { return "End the stream in Output before starting a recording." }
            if director.busy != nil { return "Finish or cancel the current task first." }
            if state.destination == .obs { return "Set up OBS in Output first." }
            if !camera.isReady { return "Connect the camera in standby first." }
            return "Use the recording controls on the camera."
        }
        switch state.destination {
        case .simulation: return "Demo takes are simulated. No video is saved."
        case .phone: return state.stopping ? "Stop recording on the phone." : "Record video and sound in Blackmagic Camera."
        case .card: return state.stopping ? "Stop recording on the camera." : "Record to the camera’s memory card."
        case .obs: return state.stopping ? "Stop the OBS recording only." : "Check the selected scene and inputs in OBS before recording."
        }
    }
}
