import SwiftUI
import StudioCore

/// A stream, a countdown and a recording are separate events. Mirror the
/// stop priority in Director.toggleRecord(), even for a body-started take.
struct RecordingBarState: Equatable {
    enum Destination { case card, phone, simulation, obs }
    enum Phase { case idle, starting, recording, stopping, checking, unknown }
    struct SeparateOBSStop: Equatable {
        let route: RecordingRoute
        let cameraSince: Date

        init?(route: RecordingRoute?, cameraSince: Date?) {
            guard let route, let cameraSince else { return nil }
            self.route = route
            self.cameraSince = cameraSince
        }

        func matches(_ current: Self?) -> Bool { current == self }
    }
    let destination: Destination
    let stopping: Bool
    let canRecord: Bool
    let canTime: Bool
    let canChooseCard: Bool
    let canChooseOBS: Bool
    let countdown: Int?
    let canCancelCountdown: Bool
    let cameraStart: Date?
    let obsSeconds: Int?
    let live: Bool
    let unknown: Bool
    let phase: Phase
    let status: String
    let statusHelp: String?
    let crossRecorderStopWarning: String?
    let demoCamera: Bool
    let otherOBSRecording: Bool
    let separateOBSStop: SeparateOBSStop?
    private let recorderID: UUID
    private let recordingSince: Date?
    private let countdownTask: Task<Void, Never>?
    private let timedShot: Shot?
    private let scriptRevision: UUID
    private let shotDuration: Double
    private let countdownSeconds: Int
    private let extraSeconds: Int

    @MainActor init(_ director: Director) {
        let camera = director.camera, obs = director.obs
        stopping = camera.recording || obs.recording
        let useOBS = !camera.recording && (obs.recording || director.targetsOBS)
        let route: Destination = useOBS ? .obs : camera.demo ? .simulation : camera.isPhone ? .phone : .card
        destination = route
        demoCamera = camera.demo
        otherOBSRecording = camera.recording && obs.isReady && !obs.recordingUnknown && obs.recording
        separateOBSStop = SeparateOBSStop(route: director.separateOBSStopRoute, cameraSince: camera.recordingSince)
        recorderID = useOBS ? obs.sessionID : camera.sessionID
        recordingSince = useOBS ? obs.recordingSince : camera.recordingSince
        countdown = director.countdown
        countdownTask = director.countdown == nil ? nil : director.task
        canCancelCountdown = director.countdown != nil && director.task?.isCancelled == false &&
            director.runningTake == nil && director.takeSince == nil
        timedShot = director.shot
        scriptRevision = director.scriptRevision
        shotDuration = director.timedShotDuration
        countdownSeconds = Director.countdownSeconds
        extraSeconds = Director.extraShotSeconds

        let available = !director.recorderBusy && !obs.commandInFlight && !camera.busy
        canTime = director.busy == nil && director.countdown == nil && director.canStartTake
        if camera.recording {
            canRecord = director.canStopConfirmedCamera
        } else if obs.recording {
            canRecord = available && obs.isReady && !obs.recordingUnknown && obs.recordingSince != nil
        } else {
            canRecord = canTime
        }

        let canChange = !camera.demo && !director.editsLocked && director.busy == nil
        canChooseCard = canChange && !(camera.prefersOBS && obs.isReady)
        canChooseOBS = canChange && obs.isReady
        let uncertain = director.uncertain
        unknown = uncertain
        let transition = camera.usesTether ? camera.tether.transition : nil
        let pending = director.recorderBusy || obs.commandInFlight || transition != nil
        let cameraPending = director.recorderBusy || camera.busy || transition != nil
        // A driver may publish the new value before the command has finished
        // verification. An unrelated OBS command does not change the camera's
        // last confirmed tally, but a camera command or transition can.
        let confirmedCameraStart = !cameraPending && camera.isReady && !camera.recordingUnknown ? camera.recordingSince : nil
        cameraStart = confirmedCameraStart
        let validOBS = obs.isReady && !obs.recordingUnknown
        live = validOBS && obs.streaming
        // OBS reports recording time in preference to stream time when both run.
        obsSeconds = !pending && validOBS && obs.active ? obs.seconds : nil

        let cameraName = camera.demo ? "demo" : camera.isPhone ? "phone" : "camera"
        let stopWarning: String?
        if obs.commandInFlight && !canRecord && (camera.recording || camera.recordingUnknown) {
            if camera.demo {
                stopWarning = "Demo Stop is unavailable while OBS is checking. The demo saves no video."
            } else if camera.isPhone {
                stopWarning = "App Stop is unavailable while OBS is checking. Check or stop recording in the phone's camera app."
            } else {
                stopWarning = "App Stop is unavailable while OBS is checking. Check or stop recording on the camera body."
            }
        } else {
            stopWarning = nil
        }
        crossRecorderStopWarning = stopWarning
        // Once a stop has been observed, the selected route can change before
        // the command returns. An OBS command and a Director recorder command
        // can overlap, so do not attribute the latter to OBS without evidence.
        let pendingName = !obs.commandInFlight && camera.busy ? cameraName : "recorder"
        if obs.commandInFlight && camera.recordingUnknown {
            phase = .unknown
            status = camera.demo ? "Demo unknown · OBS checking" : camera.isPhone ? "Phone unknown · OBS checking" : "Camera unknown · OBS checking"
            statusHelp = stopWarning
        } else if transition == "Starting camera…" {
            phase = .starting; status = "Starting \(cameraName)…"
            statusHelp = "Waiting for the \(cameraName) to confirm recording."
        } else if transition == "Stopping camera…" {
            phase = .stopping; status = "Stopping \(cameraName)…"
            statusHelp = "Waiting for the \(cameraName) to confirm the stop."
        } else if transition != nil {
            phase = .checking; status = "Checking \(cameraName)…"
            statusHelp = "Waiting for the recorder to confirm its state."
        } else if director.recorderBusy {
            if director.busy == "Starting" && director.task?.isCancelled != true {
                phase = .starting; status = "Starting \(pendingName)…"
                statusHelp = "Waiting for the recorder to confirm recording."
            } else if director.busy == nil {
                phase = .stopping; status = "Stopping \(pendingName)…"
                statusHelp = "Waiting for the recorder to confirm the stop."
            } else {
                // The timed job can be starting, ending, or joining an OBS
                // recording. Its observed recording flag can change mid-command.
                phase = .checking; status = "Checking \(pendingName)…"
                statusHelp = "Waiting for the recorder to confirm its state."
            }
        } else if obs.commandInFlight {
            phase = .checking
            if confirmedCameraStart != nil {
                status = camera.demo ? "Demo running · OBS checking" : camera.isPhone ? "Phone recording · OBS checking" : "Camera recording · OBS checking"
            } else if camera.recording {
                status = camera.demo ? "Check demo · OBS checking" : camera.isPhone ? "Check phone · OBS checking" : "Check camera · OBS checking"
            } else {
                status = "Checking OBS…"
            }
            statusHelp = stopWarning ?? "Waiting for OBS to confirm its state."
        } else if uncertain {
            phase = .unknown
            if camera.recordingUnknown && obs.recordingUnknown {
                status = camera.isPhone ? "Phone and OBS unknown" : "Camera and OBS unknown"
                statusHelp = camera.isPhone
                    ? "Check recording on the phone and in OBS. Stop there if either is still recording."
                    : "Check recording on the camera and in OBS. Stop there if either is still recording."
            } else if camera.recordingUnknown {
                status = camera.isPhone ? "Phone status unknown" : "Camera status unknown"
                statusHelp = camera.isPhone
                    ? "Check recording on the phone. Stop there if it is still recording."
                    : "Check recording on the camera. Stop on the body if it is still recording."
            } else {
                status = "OBS status unknown"
                statusHelp = "Check recording and streaming in OBS. Stop there if needed."
            }
        } else if confirmedCameraStart != nil {
            phase = .recording
            status = camera.demo ? "Simulating take" : camera.isPhone ? "Phone recording" : "Camera recording"
            statusHelp = nil
        } else if validOBS && obs.recording {
            phase = .recording; status = "OBS recording"; statusHelp = nil
        } else {
            phase = .idle; status = "No recording confirmed"; statusHelp = nil
        }
    }

    var destinationLabel: String {
        switch destination {
        case .card: return "Camera card"
        case .phone: return "Phone"
        case .simulation: return "Demo · No video saved"
        case .obs: return "OBS"
        }
    }

    var destinationIcon: String {
        switch destination {
        case .card: return "sdcard"
        case .phone: return "iphone"
        case .simulation: return "video.slash"
        case .obs: return "desktopcomputer"
        }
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

    private var durationFormat: FloatingPointFormatStyle<Double> {
        .number.precision(.fractionLength(0...1))
    }

    var timingSummary: String {
        let total = (shotDuration + Double(extraSeconds)).formatted(durationFormat)
        return "\(countdownSeconds)s countdown · \(total)s \(destination == .obs ? "section" : "take") total"
    }

    var timedEffect: String {
        switch destination {
        case .card: return "Timer stops camera after take"
        case .phone: return "Timer stops phone after take"
        case .simulation: return "Demo ends after take · No video saved"
        case .obs: return "OBS keeps recording"
        }
    }

    var countdownEffect: String {
        if destination == .obs && stopping { return "OBS keeps recording" }
        return destination == .simulation ? "Waiting to start the demo" : "Waiting to start recording"
    }

    /// A menu can stay open across recorder or take changes. Recheck the same
    /// action against the same session before accepting either input method.
    @MainActor func perform(on director: Director, timed: Bool) {
        let current = RecordingBarState(director)
        guard current.destination == destination, current.stopping == stopping,
              current.recorderID == recorderID, current.recordingSince == recordingSince else { return }
        if timed {
            guard canTime, current.canTime, current.timedShot == timedShot,
                  current.shotDuration == shotDuration, current.scriptRevision == scriptRevision else { return }
            director.runShot(directed: false)
        } else {
            guard canRecord, current.canRecord else { return }
            if !stopping {
                guard current.timedShot == timedShot, current.scriptRevision == scriptRevision else { return }
            }
            director.toggleRecord()
        }
    }

    /// Cancel only the countdown and its original job. In particular, a late
    /// click must not cancel a confirmed take or send a recorder stop.
    @MainActor func cancelCountdown(on director: Director) {
        let current = RecordingBarState(director)
        guard canCancelCountdown, current.canCancelCountdown,
              let countdownTask, countdownTask == current.countdownTask,
              current.destination == destination, current.stopping == stopping,
              current.recorderID == recorderID, current.recordingSince == recordingSince else { return }
        director.stopEverything()
    }

    /// This distinct action never routes through toggleRecord or the camera.
    /// Recheck both before queuing and when the queued task actually runs.
    @discardableResult @MainActor func stopOBSSeparately(on director: Director) -> Task<Void, Never>? {
        guard let expected = separateOBSStop,
              expected.matches(RecordingBarState(director).separateOBSStop) else { return nil }
        return Task { @MainActor in
            guard expected.matches(RecordingBarState(director).separateOBSStop) else { return }
            await director.stopOBSSeparately(expected.route, cameraSince: expected.cameraSince)
        }
    }

    var timedHelp: String {
        let timing = "\(countdownSeconds)-second countdown, then \(shotDuration.formatted(durationFormat)) seconds for the shot plus \(extraSeconds) extra seconds (\((shotDuration + Double(extraSeconds)).formatted(durationFormat)) seconds total). Runs without AI."
        switch destination {
        case .obs: return timing + " OBS keeps recording until you stop it."
        case .simulation: return timing + " The demo ends after the take. No video is saved."
        case .phone: return timing + " The timer stops the phone after the take."
        case .card: return timing + " The timer stops the camera after the take."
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

/// Last resort when even the compact row cannot fit. Each control receives
/// the available width on its own line, with Record/Stop first and visible.
struct NarrowRecordingLayout: Layout {
    let gap: CGFloat

    static func fittedWidth(proposal: CGFloat?, idealWidths: [CGFloat]) -> CGFloat {
        if let proposal, proposal.isFinite { return max(0, proposal) }
        return max(0, idealWidths.filter { $0.isFinite }.max() ?? 0)
    }

    static func rowFrames(width: CGFloat, heights: [CGFloat], gap: CGFloat) -> [CGRect] {
        var y: CGFloat = 0
        return heights.map { height in
            let frame = CGRect(x: 0, y: y, width: max(0, width), height: max(0, height))
            y = frame.maxY + max(0, gap)
            return frame
        }
    }

    private func frames(width: CGFloat, subviews: Subviews) -> [CGRect] {
        let proposal = ProposedViewSize(width: width, height: nil)
        return Self.rowFrames(width: width, heights: subviews.map { $0.sizeThatFits(proposal).height }, gap: gap)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = Self.fittedWidth(proposal: proposal.width,
                                     idealWidths: subviews.map { $0.sizeThatFits(.unspecified).width })
        return CGSize(width: width, height: frames(width: width, subviews: subviews).last?.maxY ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = self.frames(width: max(0, bounds.width), subviews: subviews)
        for (subview, frame) in zip(subviews, frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading, proposal: ProposedViewSize(width: frame.width, height: frame.height))
        }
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
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                row(state, compact: false)
                row(state, compact: true)
                narrowRow(state)
            }
            if let warning = state.crossRecorderStopWarning {
                Label {
                    Text(warning).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true)
                }
                .font(.caption).foregroundStyle(.orange)
                .accessibilityElement(children: .combine)
            }
        }
        .controlSize(.large)
        .buttonBorderShape(.capsule)
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .focusedSceneObject(director)
        .focusedSceneValue(\.recordingBar, allowShortcuts ? state : nil)
    }

    @ViewBuilder private func row(_ state: RecordingBarState, compact: Bool) -> some View {
        if compact {
            // Keep both action labels and the destination visible instead of
            // reducing the timed action to an unexplained icon at small widths.
            VStack(alignment: .leading, spacing: 8) {
                RecordingRow(gap: 10) {
                    destinationControl(state, compact: true)
                    clocks(state, compact: true)
                    recordControls(state)
                }
                HStack(spacing: 10) {
                    timedControl(state)
                    timingDetails(state, compact: true)
                    Spacer(minLength: 0)
                }
            }
        } else {
            RecordingRow(gap: 16) {
                destinationControl(state, compact: false)
                clocks(state, compact: false)
                HStack(spacing: 10) {
                    timedControl(state)
                    timingDetails(state, compact: false)
                    recordControls(state)
                }
            }
        }
    }

    private func narrowRow(_ state: RecordingBarState) -> some View {
        NarrowRecordingLayout(gap: 8) {
            if state.separateOBSStop != nil {
                separateOBSStopButton(state, narrow: true).frame(maxWidth: .infinity, alignment: .leading)
            }
            highlightedRecordButton(state, narrow: true).frame(maxWidth: .infinity, alignment: .leading)
            destinationControl(state, compact: true, narrow: true).frame(maxWidth: .infinity, alignment: .leading)
            clocks(state, compact: true, narrow: true).frame(maxWidth: .infinity, alignment: .leading)
            timedControl(state, narrow: true).frame(maxWidth: .infinity, alignment: .leading)
            timingDetails(state, compact: true).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func destinationControl(_ state: RecordingBarState, compact: Bool, narrow: Bool = false) -> some View {
        HStack(spacing: 10) {
            if !compact && state.destination != .simulation { Text("Destination").font(.callout) }
            VStack(alignment: .leading, spacing: 2) {
                destinationMenu(state, narrow: narrow)
                if state.otherOBSRecording {
                    Text("OBS also recording").font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: narrow)
                } else if state.demoCamera && state.destination == .obs {
                    Text("Demo camera").font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: narrow)
                }
            }
        }
    }

    @ViewBuilder private func timedControl(_ state: RecordingBarState, narrow: Bool = false) -> some View {
        if state.countdown != nil {
            Button {
                state.cancelCountdown(on: director)
            } label: {
                Text("Cancel countdown")
                    .lineLimit(narrow ? nil : 1)
                    .fixedSize(horizontal: false, vertical: narrow)
            }
            .disabled(!state.canCancelCountdown)
            .help("Cancel this countdown before the take starts. An existing OBS recording keeps running.")
        } else {
            Button {
                state.perform(on: director, timed: true)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "timer").accessibilityHidden(true)
                    Text(state.timedAction)
                        .lineLimit(narrow ? nil : 1)
                        .fixedSize(horizontal: false, vertical: narrow)
                }
            }
            .disabled(!state.canTime)
            .accessibilityLabel(state.timedAction)
            .help(state.timedHelp)
            .accessibilityHint(state.timedHelp)
        }
    }

    private func timingDetails(_ state: RecordingBarState, compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if state.countdown == nil {
                Text(state.timingSummary)
                Text(state.timedEffect)
            } else {
                Text(state.countdownEffect)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: !compact, vertical: true)
        .accessibilityElement(children: .combine)
    }

    private func highlightedRecordButton(_ state: RecordingBarState, narrow: Bool = false) -> some View {
        // System red brightens behind glass. Keep white text readable in both appearances.
        recordButton(state, narrow: narrow).tint(Color(.sRGB, red: 0.66, green: 0.04, blue: 0.13))
    }

    private func recordControls(_ state: RecordingBarState) -> some View {
        HStack(spacing: 8) {
            highlightedRecordButton(state)
            if state.separateOBSStop != nil { separateOBSStopButton(state) }
        }
    }

    private func separateOBSStopButton(_ state: RecordingBarState, narrow: Bool = false) -> some View {
        let device = camera.isPhone ? "phone" : "camera"
        return Button {
            state.stopOBSSeparately(on: director)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "stop.fill").accessibilityHidden(true)
                Text("Stop OBS")
                    .lineLimit(narrow ? nil : 1)
                    .fixedSize(horizontal: false, vertical: narrow)
            }.fontWeight(.semibold)
        }
        .buttonStyle(.borderedProminent)
        .tint(Color(.sRGB, red: 0.66, green: 0.04, blue: 0.13))
        .help("Stop OBS only. Check or stop the \(device) directly.")
        .accessibilityHint("Stops OBS only. Check or stop the \(device) directly.")
    }

    private func destinationMenu(_ state: RecordingBarState, narrow: Bool = false) -> some View {
        let inOBS = state.destination == .obs
        let onCamera = state.destination == .card || state.destination == .phone
        return Menu {
            if state.destination == .simulation {
                Label("Demo · No video saved", systemImage: "checkmark")
                Divider()
            }
            Button {
                if RecordingBarState(director).canChooseCard { director.preferOBS = false }
            } label: { Label(camera.isPhone ? "Phone" : "Camera card", systemImage: onCamera ? "checkmark" : (camera.isPhone ? "iphone" : "sdcard")) }
            .disabled(!state.canChooseCard || !inOBS)
            Button {
                if RecordingBarState(director).canChooseOBS { director.preferOBS = true }
            } label: { Label("OBS", systemImage: inOBS ? "checkmark" : "desktopcomputer") }
            .disabled(!state.canChooseOBS || inOBS)
            Divider()
            Button(obs.isReady ? "Show Output" : "OBS setup…", action: showOutput)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: state.destinationIcon)
                Text(state.destinationLabel)
                    .lineLimit(narrow ? nil : 1)
                    .fixedSize(horizontal: false, vertical: narrow)
                    .layoutPriority(1)
                Image(systemName: "chevron.down").font(.caption.bold()).foregroundStyle(.secondary)
            }
        }
        .menuStyle(.button).buttonStyle(.bordered).menuIndicator(.hidden)
        .accessibilityLabel("Recording destination")
        .accessibilityValue(state.destinationLabel)
        .help(state.destination == .simulation && state.otherOBSRecording ? "The demo saves no video. OBS is recording separately and may save video." :
              state.destination == .simulation ? "Demo takes are simulated. No video is saved." :
              state.demoCamera && inOBS ? "The camera is simulated, but OBS may save video." :
              "Choose where to record or open Output to set up OBS.")
    }

    private func clocks(_ state: RecordingBarState, compact: Bool, narrow: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(state.status)
                .font(.caption.weight(.medium))
                .lineLimit(narrow ? nil : 1)
                .fixedSize(horizontal: false, vertical: narrow)
                .help(state.statusHelp ?? state.status)
                .accessibilityHint(state.statusHelp ?? "")
            if let start = state.cameraStart {
                TimelineView(.periodic(from: .now, by: 1)) { tick in
                    let elapsed = RecordingBarState.timecode(Int(tick.date.timeIntervalSince(start)))
                    Text((camera.demo ? "Demo " : camera.isPhone ? "Phone " : "Camera ") + elapsed)
                        .fixedSize(horizontal: false, vertical: narrow)
                }
            }
            if let seconds = state.obsSeconds {
                HStack(spacing: 6) {
                    Text((obs.recording ? "OBS " : "Live ") + RecordingBarState.timecode(seconds))
                        .fixedSize(horizontal: false, vertical: narrow)
                    if state.live && obs.recording { Text("Live").font(.caption.bold()) }
                }
            }
            if state.cameraStart == nil && state.obsSeconds == nil {
                Text(state.phase == .idle ? "00:00:00" : "––:––:––")
                    .foregroundStyle(.primary)
                    .accessibilityLabel(state.phase == .idle ? "No recording confirmed" : "Elapsed time unavailable")
            }
        }
        .font((state.cameraStart != nil && state.obsSeconds != nil ? Font.body : compact ? .title3 : .title2).weight(.medium))
        .monospacedDigit()
    }

    @ViewBuilder private func recordButton(_ state: RecordingBarState, narrow: Bool = false) -> some View {
        let button = Button {
            state.perform(on: director, timed: false)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: state.stopping ? "stop.fill" : "circle.fill")
                    .frame(width: 14).accessibilityHidden(true)
                Text(state.action)
                    .lineLimit(narrow ? nil : 1)
                    .fixedSize(horizontal: false, vertical: narrow)
            }.fontWeight(.semibold).frame(minWidth: narrow ? 0 : 112)
        }
        .disabled(!state.canRecord)
        .help(recordHelp(state))
        .accessibilityHint(recordHelp(state))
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
            if let warning = state.crossRecorderStopWarning { return warning }
            if director.recorderBusy || obs.commandInFlight || camera.busy { return "Wait for the current command to finish." }
            if camera.recordingUnknown { return camera.isPhone ? "Check recording on the phone." : "Check the recording indicator on the camera." }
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
