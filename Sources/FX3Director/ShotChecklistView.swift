import SwiftUI
import StudioCore

/// The same action path is used by both shot pickers. The reader is updated
/// only after the Director has accepted the change; it never controls a recorder.
@MainActor enum ShotChecklistActions {
    struct CameraContext: Equatable {
        let demo: Bool
        let cameraSession: UUID

        @MainActor init(camera: Camera) {
            demo = camera.demo
            cameraSession = camera.sessionID
        }
    }

    /// Bind a rendered control or editor to both the plan it showed and the
    /// camera mode/session in which it was created. A mode switch alone need
    /// not change scriptRevision, particularly when demo made no edits.
    struct Context: Equatable {
        let revision: UUID
        let camera: CameraContext

        @MainActor init(director: Director) {
            revision = director.scriptRevision
            camera = CameraContext(camera: director.camera)
        }
    }

    static func requireCurrent(_ context: Context, director: Director) throws {
        // Leaving camera-only demo can restore a live snapshot lazily. That
        // restoration invalidates the displayed action even if its camera
        // context was captured after the driver left demo but before redraw.
        let restored = director.restoreDemoIfNeeded()
        guard !restored, context.camera == CameraContext(camera: director.camera) else {
            throw CameraError("Camera mode or connection changed. Review the shot controls before trying again; copy any unsaved draft before reopening its editor.")
        }
        guard context.revision == director.scriptRevision else { throw ShotPlanError.stale }
    }

    static func select(_ id: UUID, expecting context: Context, director: Director, reader: PrompterSession) throws {
        try requireCurrent(context, director: director)
        try director.selectShot(id: id)
        reader.syncShot()
    }

    static func setDone(_ done: Bool, shotID: UUID, expecting context: Context, director: Director) throws {
        try requireCurrent(context, director: director)
        try director.setShotDone(done, shotID: shotID)
    }

    static func doneAndNext(expectedShotID: UUID, expecting context: Context,
                            director: Director, reader: PrompterSession) throws {
        try requireCurrent(context, director: director)
        try director.doneAndNext(expectedShotID: expectedShotID, expecting: context.revision)
        reader.syncShot()
    }

    static func retake(expectedShotID: UUID, expecting context: Context,
                       director: Director, reader: PrompterSession) throws {
        try requireCurrent(context, director: director)
        try director.retakeShot(expectedShotID: expectedShotID, expecting: context.revision)
        guard reader.active, reader.followsShots else { return }
        reader.syncShot()
        reader.restart()
    }

    static func setFlag(_ flagged: Bool, takeID: UUID, director: Director, expecting context: Context) throws {
        // A flag belongs to the rendered history row as well as its camera
        // mode. Do not apply it after selection or the plan has changed.
        try requireCurrent(context, director: director)
        // A stale click must not edit metadata after a countdown or take begins.
        guard director.canChangeShot else { throw CameraError("Finish the current take or check the recorder before changing a flag.") }
        guard director.shotHistory.first(where: { $0.id == takeID })?.flagged == !flagged else {
            throw CameraError("The take flag changed. Review take history and try again.")
        }
        try director.setTakeFlag(flagged, takeID: takeID)
    }

    static func retryFlag(_ id: UUID, director: Director, expecting context: CameraContext) -> Bool {
        guard context == CameraContext(camera: director.camera) else { return false }
        return director.retryFailedFlagWrite(expecting: id)
    }

    static func discardFlag(_ id: UUID, director: Director, expecting context: CameraContext) -> Bool {
        guard context == CameraContext(camera: director.camera) else { return false }
        return director.discardFailedFlagWrite(expecting: id)
    }

    static func fields(title: String, line: String, framing: String, light: String, seconds: String) throws -> ShotFields {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CameraError("Give this shot a title.")
        }
        guard let duration = Int(seconds.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw CameraError("Enter the duration as a whole number of seconds.")
        }
        return ShotFields(title: title, line: line, framing: framing, light: light, seconds: duration)
    }

    @discardableResult static func saveShot(_ fields: ShotFields, shotID: UUID?, expecting context: Context,
                                            director: Director, reader: PrompterSession) throws -> UUID {
        try requireCurrent(context, director: director)
        let id: UUID
        if let shotID {
            try director.editShot(id: shotID, fields: fields, expecting: context.revision)
            id = shotID
        } else {
            id = try director.addShot(fields, expecting: context.revision)
        }
        reader.syncShot()
        return id
    }

    static func savePlan(title: String, look: String, expecting context: Context, director: Director) throws {
        try requireCurrent(context, director: director)
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CameraError("Give this plan a title.")
        }
        try director.editScript(title: title, look: look, expecting: context.revision)
    }
}

/// Keep visible and spoken status identical, including zero and legacy counts.
struct ShotChecklistRowState: Identifiable {
    let shot: Shot
    let index: Int
    let selected: Bool
    let attempts: Int
    let countUncertain: Bool

    var id: UUID { shot.id }
    var title: String {
        shot.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Untitled shot" : shot.title
    }
    var status: String { shot.good ? "Done" : "Not done" }
    var attemptCount: String { ShotChecklistText.attemptCount(attempts, uncertain: countUncertain) }
    var accessibilityLabel: String { "\(index + 1). \(title), \(status), \(attemptCount)" }

    @MainActor static func rows(for director: Director) -> [Self] {
        guard let script = director.script else { return [] }
        return script.shots.enumerated().map { index, shot in
            Self(shot: shot, index: index, selected: director.shot?.id == shot.id,
                 attempts: director.takeCount(for: shot.id),
                 countUncertain: director.takeCountIsUncertain(for: shot.id))
        }
    }
}

enum ShotChecklistText {
    static func attemptCount(_ count: Int, uncertain: Bool = false) -> String {
        uncertain ? "Attempt count uncertain" : "\(count) \(count == 1 ? "attempt" : "attempts")"
    }

    static let legacyOBSCountNote = "Some OBS records may describe the same recording, including sections on another shot. The count is uncertain; check the saved plan and take history."
    static let observedCountNote = "Observed external recordings may be missed or duplicated. The shot shown was selected when the app first noticed recording, not necessarily when it began. Check the recorder and take history."
    static let countUncertaintyNote = "Saved totals and take records cannot be matched with certainty. Check the saved plan and take history."
    static let noAppTrackedAttempts = "No app-tracked attempts yet."
    static let bodyStartedHistoryNote = "External recordings are logged only when the app observes a transition from idle. Short takes, reconnects and recordings already running when connected may be missed."
    static let replacementWarning = "The current plan and its checklist progress will be replaced; you cannot reopen that plan from the checklist. Its shot-linked attempts will no longer appear in the new checklist. Saved take logs, flags and original recordings are not deleted. Your separate My script draft is unchanged."

    static func outcome(_ outcome: TakeRecord.Outcome) -> String {
        switch outcome {
        case .starting: return "Starting"
        case .recording: return "Recording"
        case .stopped: return "Recording stopped"
        case .marked: return "Timed section ended · app history only"
        case .cancelled: return "Cancelled"
        case .interrupted: return "Interrupted"
        case .unknown: return "Outcome unknown · check the recorder or footage"
        }
    }

    static func attemptSource(_ attempt: ShotAttempt, simulatedOnly: Bool, cameraDemo: Bool,
                              demoAttemptIDs: Set<UUID>) -> String {
        if simulatedOnly || (cameraDemo && demoAttemptIDs.contains(attempt.id)) {
            return "Simulated · No video saved"
        }
        let source = attempt.record.destination == .obs ? "OBS" : "Camera or phone"
        return attempt.record.observedExternally == true ? source + " · observed externally" : source
    }

    static func obsStartOffset(_ record: TakeRecord) -> String? {
        guard record.destination == .obs, let offset = record.offset else { return nil }
        return "Approximate start offset from app history: \(offset)s · may be stale; not an OBS marker"
    }
}

/// Preserve every journal entry, but number only entries included in the
/// shot's attempt count. The continuous OBS file is evidence in its own right.
struct ShotChecklistHistoryRow: Identifiable {
    let attempt: ShotAttempt
    let name: String
    var id: UUID { attempt.id }

    static func rows(_ attempts: [ShotAttempt], legacy: Int, countUncertain: Bool = false) -> [Self] {
        var number = 0
        return attempts.map { attempt in
            guard attempt.countsAsAttempt else {
                return Self(attempt: attempt, name: "Enclosing OBS recording")
            }
            number += 1
            if countUncertain { return Self(attempt: attempt, name: "History record \(number)") }
            return Self(attempt: attempt, name: legacy > 0 ? "Logged attempt \(number)" : "Attempt \(number)")
        }
    }
}

/// Keep in-progress text even if another window replaces the plan and the
/// edited row disappears. A stale revision still cannot be saved over it.
@MainActor final class ChecklistEditor: ObservableObject, Identifiable {
    enum Kind { case add, shot(UUID), plan }
    let id = UUID()
    let kind: Kind
    let context: ShotChecklistActions.Context
    var revision: UUID { context.revision }
    @Published var title: String
    @Published var line: String
    @Published var framing: String
    @Published var light: String
    @Published var seconds: String
    @Published var planTitle: String
    @Published var planLook: String
    @Published var problem: String?

    init(kind: Kind, context: ShotChecklistActions.Context, fields: ShotFields, planTitle: String, planLook: String) {
        self.kind = kind; self.context = context
        title = fields.title; line = fields.line; framing = fields.framing; light = fields.light
        seconds = String(fields.seconds)
        self.planTitle = planTitle; self.planLook = planLook
    }

    var shotID: UUID? {
        if case .shot(let id) = kind { return id }
        return nil
    }

    static func problemMessage(for error: Error) -> String {
        if let planError = error as? ShotPlanError, case .stale = planError {
            return "The shot plan changed. Copy any unsaved draft, then reopen the editor to review the current plan."
        }
        return error.localizedDescription
    }
}

/// Keep transient checklist state for the lifetime of its window and mode.
@MainActor final class ChecklistViewState: ObservableObject {
    @Published var editor: ChecklistEditor?
    @Published var actionProblem: String?
    @Published var showAttempts = false
    @Published var confirmingFlagDiscard = false
    var flagToDiscard: UUID?
    var flagDiscardContext: ShotChecklistActions.CameraContext?
}

/// Lives inside the inspector's existing scroll view; no list has its own cap
/// or scrolling region. Selected details and actions stay beside their row.
struct ShotChecklistView: View {
    @ObservedObject var d: Director
    // These observations keep recorder-dependent enabled states current even
    // when the Director itself has not published a change.
    @ObservedObject var camera: Camera
    @ObservedObject var obs: OBS
    @ObservedObject var prompter: PrompterSession
    @Binding var showShotLines: Bool
    @ObservedObject var state: ChecklistViewState

    init(d: Director, camera: Camera, obs: OBS, prompter: PrompterSession, showShotLines: Binding<Bool>,
         state: ChecklistViewState) {
        self.d = d; self.camera = camera; self.obs = obs; self.prompter = prompter
        _showShotLines = showShotLines
        _state = ObservedObject(wrappedValue: state)
    }

    private var canEditPlan: Bool { d.canEditShotPlan }

    var body: some View {
        let rows = ShotChecklistRowState.rows(for: d)
        let context = ShotChecklistActions.Context(director: d)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Shot checklist").font(.title2.bold())
                Spacer(minLength: 8)
                Button("Add shot…") { openEditor(.add, expecting: context) }
                    .disabled(!canEditPlan || state.editor != nil)
            }
            if camera.demo || camera.simulatedOnly {
                Text("Demo checklist changes, flags and simulated attempts are temporary. Saved live progress and recordings are unchanged.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let script = d.script {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(script.title.isEmpty ? "Untitled plan" : script.title)
                        .font(.headline).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Edit plan…") { openEditor(.plan, expecting: context) }
                        .buttonStyle(.link).disabled(!canEditPlan || state.editor != nil)
                }
                if !script.look.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(script.look).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let problem = d.scriptProblem { warning(problem) }
            if let problem = d.historyProblem { warning(problem) }
            if let description = d.failedFlagChangeDescription {
                Text("Unconfirmed: \(description)")
                    .font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            }
            if d.hasRecoverableFlagFailure, let id = d.failedFlagChangeID {
                let flagContext = context.camera
                VStack(alignment: .leading, spacing: 6) {
                    Text("The attempted flag change is retained until you retry or discard it.")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Retry flag save") {
                            if !ShotChecklistActions.retryFlag(id, director: d, expecting: flagContext) {
                                state.actionProblem = "The flag change or camera state changed. Review take history and try again."
                            }
                        }
                        .disabled(!d.canResolveFlagFailure)
                        .help("Finish the current take and leave camera demo before retrying a live flag change.")
                        Button("Discard flag change…") {
                            state.flagToDiscard = id
                            state.flagDiscardContext = flagContext
                            state.confirmingFlagDiscard = true
                        }
                        .disabled(!d.canDiscardFlagFailure)
                        .help("Leave camera demo before discarding a live flag change.")
                    }
                }
            }
            if let problem = state.actionProblem {
                HStack(alignment: .top) {
                    warning(problem)
                    Spacer(minLength: 0)
                    Button("Dismiss") { state.actionProblem = nil }.buttonStyle(.link)
                }
            }
            if rows.isEmpty {
                Text("No shots yet. Add a shot to start your checklist.")
                    .foregroundStyle(Color.primary.opacity(0.76))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let editor = state.editor, editor.shotID == nil || !rows.contains(where: { $0.id == editor.shotID }) {
                editorView(editor)
            }
            ForEach(rows) { row in
                VStack(alignment: .leading, spacing: 8) {
                    shotRow(row, expecting: context)
                    if row.selected { selectedDetails(row.shot, expecting: context) }
                    if let editor = state.editor, editor.shotID == row.id { editorView(editor) }
                }
            }
            if !rows.isEmpty {
                Toggle("Automatic shot lines", isOn: $showShotLines).disabled(d.prompting)
                    .help("Show the selected shot over the preview and scroll its lines when you record.")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .alert("Discard the flag change?", isPresented: $state.confirmingFlagDiscard) {
            Button("Keep change", role: .cancel) { state.flagToDiscard = nil; state.flagDiscardContext = nil }
            Button("Discard change", role: .destructive) {
                if let id = state.flagToDiscard, let context = state.flagDiscardContext,
                   !ShotChecklistActions.discardFlag(id, director: d, expecting: context) {
                    state.actionProblem = "The flag change or camera state changed. Review take history and try again."
                }
                state.flagToDiscard = nil
                state.flagDiscardContext = nil
            }
        } message: {
            Text("The displayed flags stay as they were. Take logs and recordings are not changed.")
        }
    }

    private func shotRow(_ row: ShotChecklistRowState, expecting context: ShotChecklistActions.Context) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Button {
                perform { try ShotChecklistActions.select(row.id, expecting: context, director: d, reader: prompter) }
            } label: {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: row.shot.good ? "checkmark.circle.fill" : row.selected ? "circle.inset.filled" : "circle")
                        .foregroundStyle(row.shot.good ? Color.green : row.selected ? Color.accentColor : Color.secondary)
                        .frame(width: 16).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(row.index + 1). \(row.title)").fontWeight(.medium)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("\(row.status) · \(row.attemptCount)")
                            .font(.caption).foregroundStyle(Color.primary.opacity(0.76))
                    }
                    Spacer(minLength: 0)
                }
                .padding(8).frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                .contentShape(Rectangle())
                .background(row.selected ? Color.accentColor.opacity(0.15) : .clear,
                            in: RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain).disabled(!d.canChangeShot)
            .accessibilityLabel(row.accessibilityLabel)
            .accessibilityAddTraits(row.selected ? .isSelected : [])
            .accessibilityHint("Select this shot")
            if row.shot.good {
                Button("Clear done") {
                    perform { try ShotChecklistActions.setDone(false, shotID: row.id, expecting: context, director: d) }
                }
                .buttonStyle(.link).controlSize(.small).disabled(!d.canChangeShot)
                .accessibilityLabel("Clear done for \(row.title)")
            }
        }
    }

    private func selectedDetails(_ shot: Shot, expecting context: ShotChecklistActions.Context) -> some View {
        // These values belong to this rendered control, not whichever shot is
        // current when a queued or double-clicked action finally arrives.
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Selected shot").font(.subheadline.weight(.semibold))
                Spacer()
                Button("Edit shot…") { openEditor(.shot(shot.id), expecting: context) }
                    .buttonStyle(.link).disabled(!canEditPlan || state.editor != nil)
            }
            let duration = shot.duration.formatted(.number.precision(.fractionLength(0...1)))
            Text("Duration: \(shot.seconds) seconds" +
                 (shot.duration > Double(shot.seconds) ? " · shot timing \(duration) seconds" : ""))
                .font(.callout).monospacedDigit()
            if shot.hasLines {
                cue("Lines", shot.line)
            } else {
                Text("No lines for this shot.").font(.callout).foregroundStyle(.secondary)
            }
            if !shot.framing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { cue("Framing", shot.framing) }
            if !shot.light.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { cue("Light", shot.light) }
            HStack(spacing: 8) {
                Button("Retake") {
                    perform { try ShotChecklistActions.retake(expectedShotID: shot.id, expecting: context,
                                                              director: d, reader: prompter) }
                }.frame(maxWidth: .infinity).disabled(!d.canChangeShot)
                Button("Done & next") {
                    perform { try ShotChecklistActions.doneAndNext(expectedShotID: shot.id, expecting: context,
                                                                   director: d, reader: prompter) }
                }.frame(maxWidth: .infinity).disabled(!d.canChangeShot)
            }
            if !shot.good {
                Button("Mark done without moving") {
                    perform { try ShotChecklistActions.setDone(true, shotID: shot.id, expecting: context, director: d) }
                }.buttonStyle(.link).disabled(!d.canChangeShot)
            }
            Text("Retake resets the shot reader. Start recording separately.")
                .font(.callout).foregroundStyle(Color.primary.opacity(0.76))
                .fixedSize(horizontal: false, vertical: true)
            attemptHistory(for: shot, expecting: context)
        }
        .padding(.leading, 24).padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func cue(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func attemptHistory(for shot: Shot, expecting context: ShotChecklistActions.Context) -> some View {
        let attempts = d.attempts(for: shot.id)
        let legacy = d.legacyUnloggedTakeCount(for: shot.id)
        let count = d.takeCount(for: shot.id)
        let countUncertain = d.takeCountIsUncertain(for: shot.id)
        let reservedUnlogged = d.reservedUnloggedAttemptCount(for: shot.id)
        let rows = ShotChecklistHistoryRow.rows(attempts, legacy: legacy, countUncertain: countUncertain)
        return DisclosureGroup("Attempt history · \(ShotChecklistText.attemptCount(count, uncertain: countUncertain))", isExpanded: $state.showAttempts) {
            VStack(alignment: .leading, spacing: 10) {
                if count == 0 && !countUncertain && rows.isEmpty && reservedUnlogged == 0 {
                    Text(ShotChecklistText.noAppTrackedAttempts).font(.callout).foregroundStyle(.secondary)
                }
                Text(ShotChecklistText.bodyStartedHistoryNote)
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if countUncertain {
                    Text(attempts.contains(where: { $0.record.observedExternally == true }) ? ShotChecklistText.observedCountNote :
                         d.legacyOBSCountIsUncertain(for: shot.id) ? ShotChecklistText.legacyOBSCountNote : ShotChecklistText.countUncertaintyNote)
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else if legacy > 0 {
                    Text("\(legacy) saved \(legacy == 1 ? "take has" : "takes have") no individual attempt log.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if reservedUnlogged > 0 {
                    Text("\(reservedUnlogged) reserved \(reservedUnlogged == 1 ? "attempt has" : "attempts have") no individual log; the outcome is unknown.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(rows) { row in
                    let attempt = row.attempt
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.name).font(.callout.weight(.medium))
                            Text(ShotChecklistText.outcome(attempt.outcome))
                                .font(.callout).fixedSize(horizontal: false, vertical: true)
                            Text(ShotChecklistText.attemptSource(attempt, simulatedOnly: camera.simulatedOnly,
                                                                 cameraDemo: camera.demo, demoAttemptIDs: d.demoAttemptIDs))
                                .font(.caption).foregroundStyle(.secondary)
                            if let offset = ShotChecklistText.obsStartOffset(attempt.record) {
                                Text(offset)
                                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                            if !attempt.countsAsAttempt {
                                Text("Not counted as an additional attempt.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if attempt.flagged {
                                Label("Flagged", systemImage: "flag.fill").font(.caption)
                            }
                        }
                        Spacer(minLength: 0)
                        Button(attempt.flagged ? "Clear flag" : "Flag") {
                            perform {
                                try ShotChecklistActions.setFlag(!attempt.flagged, takeID: attempt.id,
                                                                 director: d, expecting: context)
                            }
                        }
                        .buttonStyle(.link).controlSize(.small)
                        .disabled(!d.canChangeShot || !d.canFlagTakes)
                        .accessibilityLabel("\(attempt.flagged ? "Clear flag for" : "Flag") \(row.name)")
                    }
                }
                Text("Flags do not change recordings or take logs.")
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(.top, 8)
        }
    }

    private func warning(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .font(.callout).fixedSize(horizontal: false, vertical: true)
    }

    private func perform(_ action: () throws -> Void) {
        do { try action(); state.actionProblem = nil }
        catch { state.actionProblem = error.localizedDescription }
    }

    private func openEditor(_ kind: ChecklistEditor.Kind, expecting context: ShotChecklistActions.Context) {
        perform {
            try ShotChecklistActions.requireCurrent(context, director: d)
            guard state.editor == nil else { throw CameraError("Finish or cancel the current editor before opening another.") }
            guard d.canEditShotPlan else { throw ShotPlanError.busy }
            let shot: Shot?
            if case .shot(let id) = kind { shot = d.script?.shots.first { $0.id == id } }
            else { shot = nil }
            if case .shot = kind, shot == nil { throw ShotPlanError.missingShot }
            state.editor = ChecklistEditor(kind: kind, context: context,
                                           fields: shot.map(ShotFields.init) ?? ShotFields(title: "", line: "", framing: "", light: "", seconds: 15),
                                           planTitle: d.script?.title ?? "", planLook: d.script?.look ?? "")
        }
    }

    @ViewBuilder private func editorView(_ request: ChecklistEditor) -> some View {
        switch request.kind {
        case .plan:
            ChecklistPlanEditor(d: d, request: request, canEdit: canEditPlan) { state.editor = nil }.id(request.id)
        case .add, .shot:
            ChecklistShotEditor(d: d, prompter: prompter, request: request, canEdit: canEditPlan) { state.editor = nil }.id(request.id)
        }
    }
}

private struct ChecklistShotEditor: View {
    @ObservedObject var d: Director
    @ObservedObject var prompter: PrompterSession
    @ObservedObject var request: ChecklistEditor
    let canEdit: Bool
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(request.shotID == nil ? "Add a shot" : "Edit shot").font(.headline)
            Text("Dialogue and cues are optional. Editing keeps the shot’s progress and attempts.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Group {
                Text("Shot title").font(.caption.weight(.semibold))
                TextField("Shot title", text: $request.title)
                Text("Dialogue (optional)").font(.caption.weight(.semibold))
                TextField("Dialogue (optional)", text: $request.line, axis: .vertical).lineLimit(2...5)
                Text("Framing cue (optional)").font(.caption.weight(.semibold))
                TextField("Framing cue (optional)", text: $request.framing, axis: .vertical).lineLimit(1...4)
                Text("Light cue (optional)").font(.caption.weight(.semibold))
                TextField("Light cue (optional)", text: $request.light, axis: .vertical).lineLimit(1...4)
                Text("Duration in seconds").font(.caption.weight(.semibold))
                TextField("Duration in seconds", text: $request.seconds)
            }.textFieldStyle(.roundedBorder).disabled(!canEdit)
            Text("Use 1–600 seconds; a plan can total up to one hour.")
                .font(.caption).foregroundStyle(.secondary)
            if !canEdit {
                Text("Finish the current recording or task before editing the plan.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let problem = request.problem { Label(problem, systemImage: "exclamationmark.triangle").font(.callout) }
            HStack {
                Button("Cancel", action: close)
                Spacer()
                Button(request.shotID == nil ? "Add shot" : "Save shot") { save() }
                    .disabled(!canEdit)
            }
        }
        .padding(10).background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    private func save() {
        do {
            let fields = try ShotChecklistActions.fields(title: request.title, line: request.line,
                                                         framing: request.framing, light: request.light,
                                                         seconds: request.seconds)
            try ShotChecklistActions.saveShot(fields, shotID: request.shotID, expecting: request.context,
                                              director: d, reader: prompter)
            close()
        } catch { request.problem = ChecklistEditor.problemMessage(for: error) }
    }
}

private struct ChecklistPlanEditor: View {
    @ObservedObject var d: Director
    @ObservedObject var request: ChecklistEditor
    let canEdit: Bool
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Edit plan details").font(.headline)
            Text("Shots, attempts and done marks stay in place.")
                .font(.callout).foregroundStyle(.secondary)
            Group {
                Text("Plan title").font(.caption.weight(.semibold))
                TextField("Plan title", text: $request.planTitle)
                Text("Look notes (optional)").font(.caption.weight(.semibold))
                TextField("Look notes (optional)", text: $request.planLook, axis: .vertical).lineLimit(2...5)
            }.textFieldStyle(.roundedBorder).disabled(!canEdit)
            if !canEdit {
                Text("Finish the current recording or task before editing the plan.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let problem = request.problem { Label(problem, systemImage: "exclamationmark.triangle").font(.callout) }
            HStack {
                Button("Cancel", action: close)
                Spacer()
                Button("Save plan") { save() }.disabled(!canEdit)
            }
        }
        .padding(10).background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    private func save() {
        do {
            try ShotChecklistActions.savePlan(title: request.planTitle, look: request.planLook,
                                              expecting: request.context, director: d)
            close()
        } catch { request.problem = ChecklistEditor.problemMessage(for: error) }
    }
}
