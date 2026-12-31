import SwiftUI

extension UIState {
    /// Browsing reader options must not interrupt the selected shot. A started
    /// reader takes over, including while paused or waiting for a browser.
    func previewShot(_ director: Director, reader: PrompterSession, hasHDMI: Bool) -> Shot? {
        guard prompter, !reader.active, !director.directing, director.ask == nil,
              director.camera.isReady || hasHDMI, let shot = director.shot, shot.hasLines else { return nil }
        return shot
    }
}

struct StudioMonitor: View {
    @EnvironmentObject private var prompter: PrompterSession
    @ObservedObject var camera: Camera
    @ObservedObject var director: Director
    @ObservedObject var hdmi: HDMI
    @ObservedObject var obs: OBS
    @ObservedObject var ui: UIState
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    private var solidOverlays: Bool { reduceTransparency || contrast == .increased }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                status
                if obs.isReady && !obs.recordingUnknown {
                    if obs.recording { Label("OBS recording", systemImage: "record.circle.fill").foregroundStyle(.red) }
                    if obs.streaming { Label("Live", systemImage: "dot.radiowaves.left.and.right").foregroundStyle(.red) }
                }
                Spacer()
                if director.listening && !director.prompting {
                    Image(systemName: "mic.fill").accessibilityLabel("Director microphone enabled")
                }
                if let minutes = camera.minutesLeft {
                    Label(camera.isPhone ? "\(minutes) min on phone" : "\(minutes) min on card", systemImage: camera.isPhone ? "iphone" : "sdcard")
                }
                if let battery = camera.battery {
                    Label("\(battery)%", systemImage: Self.batterySymbol(battery))
                        .foregroundStyle(battery < 20 ? Color.orange : Color.white)
                        .accessibilityLabel("Camera battery \(battery) percent")
                }
            }
            .font(.callout.weight(.medium)).monospacedDigit().lineLimit(1)
            .padding(.horizontal, 16).frame(height: 34)
            GeometryReader { area in
                monitor(height: area.size.height)
            }.clipped()
            HStack {
                Label(hdmi.activeID == nil ? camera.previewTransport + " preview" : "HDMI preview", systemImage: "display")
                if camera.usesTether, camera.isReady, hdmi.activeID == nil {
                    PreviewRate(frames: camera.tether.frames)
                }
                Spacer()
                if camera.demo {
                    Text("Simulated camera")
                } else if !camera.isReady && hdmi.activeID != nil {
                    if camera.connecting || camera.simulatedOnly {
                        Text("Monitor only")
                    } else {
                        Text(verbatim: connectionHint).truncationMode(.middle)
                        ConnectCameraButton(director).controlSize(.small).fixedSize()
                    }
                } else if camera.isReady && !camera.canRecord && !director.uncertain && !camera.busy {
                    Text("Use the camera to record")
                } else if ui.portrait {
                    Text("9:16 guide only")
                }
            }
            .lineLimit(1).font(.caption).foregroundStyle(.white.opacity(solidOverlays ? 1 : 0.78))
            .padding(.horizontal, 16).frame(height: 29)
        }
        .background(.black)
        .overlay {
            if !director.uncertain && (camera.recording || obs.active) {
                Rectangle().strokeBorder(.red, lineWidth: 2).allowsHitTesting(false)
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private var connectionHint: String {
        if let phone = camera.retryPhone { return phone.label }
        if camera.isPhone { return "Use Wi-Fi to control the phone" }
        if camera.source.id == "gphoto" { return "Use USB to read settings" }
        return "Use USB to control \(camera.source.rawValue)"
    }

    static func batterySymbol(_ level: Int) -> String {
        switch level {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    @ViewBuilder private var status: some View {
        if let transition = camera.usesTether ? camera.tether.transition : nil {
            Label(transition, systemImage: "clock")
        } else if director.recorderBusy || obs.commandInFlight {
            Label("Checking recorder…", systemImage: "clock")
        } else if camera.recordingUnknown {
            Label("Check camera", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        } else if camera.recording {
            Label(camera.demo ? "Simulating take" : "Camera recording", systemImage: "record.circle.fill")
                .foregroundStyle(.red)
        } else if camera.connecting {
            Label("Connecting…", systemImage: "cable.connector")
        } else if camera.isReady {
            Label {
                Text(obs.active ? "Camera connected" : "Standby")
            } icon: {
                Image(systemName: "checkmark.circle").foregroundStyle(.green)
            }
        } else {
            Label(hdmi.activeID == nil ? "Camera disconnected" : "Camera controls disconnected", systemImage: "cable.connector")
        }
    }

    private func monitor(height: CGFloat) -> some View {
        let frame = prompter.destination == .overlay && prompter.frame?.kind != "silent" ? prompter.frame : nil
        let shot = ui.previewShot(director, reader: prompter, hasHDMI: hdmi.activeID != nil)
        let readerHeight = min(frame == nil ? 140 : 178, height * 0.40)
        let inset = frame == nil && shot == nil ? 0 : readerHeight + 12
        let remaining = max(0, height - inset)
        return ZStack {
            Color.black
            picture(inset: inset)
            if let frame {
                PrompterReader(frame: frame, overlay: true)
                    .frame(height: readerHeight)
                    .frame(maxWidth: 780)
                    .background(.black.opacity(solidOverlays ? 1 : 0.68), in: RoundedRectangle(cornerRadius: 12))
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .allowsHitTesting(false)
            } else if let shot {
                Prompter(shot: shot, since: director.shotScrollStart, height: readerHeight,
                         layout: prompter.layout(for: .overlay))
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            // Playback continues through countdowns and questions. Keep both visible.
            if let n = director.countdown {
                let diameter = min(170, max(1, remaining - 24))
                Text("\(n)").font(.system(size: diameter * 0.82, weight: .semibold)).monospacedDigit()
                    .frame(width: diameter, height: diameter)
                    .background(.black.opacity(solidOverlays ? 1 : 0.7), in: Circle())
                    .accessibilityLabel("Countdown \(n)")
                    .padding(.top, inset)
            } else if let question = director.ask {
                direction(question, compact: remaining < 220).padding(.top, inset)
            }
        }
    }

    // Keep video full size. Connection controls and camera messages go below the reader.
    @ViewBuilder private func picture(inset: CGFloat) -> some View {
        if hdmi.activeID == nil && !camera.isReady {
            CameraConnection(camera: camera, director: director, hdmi: hdmi)
                .padding(.top, inset)
        } else if hdmi.activeID == nil && camera.usesTether && !camera.isPhone && camera.tether.transition != nil {
            ProgressView().controlSize(.small).padding(.top, inset)
        } else if hdmi.activeID == nil && camera.isPhone && camera.recording && camera.frames.stamp == nil {
            Text("Recording on the phone. If preview hasn’t started, it will connect after the take.")
                .multilineTextAlignment(.center).padding().padding(.top, inset)
        } else if hdmi.activeID == nil && camera.recording && camera.pausesPreviewForTake {
            if !camera.recordingUnknown {
                VStack(spacing: 8) {
                    Label("USB preview paused", systemImage: "pause.circle").font(.title2.bold())
                    Text("Preview resumes when the camera confirms the stop.").foregroundStyle(.secondary)
                }.multilineTextAlignment(.center).padding().padding(.top, inset)
            }
        } else if hdmi.activeID == nil && camera.usesTether && !camera.isPhone && camera.tether.applying {
            ProgressView("Checking camera settings…").padding(.top, inset)
        } else if hdmi.activeID == nil && !camera.supportsPreview {
            Text("USB preview unavailable. Choose an HDMI input in Monitor.").padding().padding(.top, inset)
        } else {
            Viewer(frames: camera.frames, guides: ui.guides, portrait: ui.portrait, hdmi: hdmi.source,
                   messageInset: inset)
        }
    }

    private func direction(_ prompt: String, compact: Bool) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            VStack(spacing: compact ? 6 : 12) {
                ScrollView {
                    Text(prompt).font((compact ? Font.title3 : .title).weight(.semibold)).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }.frame(maxHeight: 130)
                HStack {
                    Button("Done") { director.answer("Done") }.buttonStyle(.borderedProminent)
                    Button("I can’t do that") { director.answer("I can't do that") }
                    Button("Skip") { director.answer("Skip this one") }
                }.controlSize(compact ? .regular : .large)
                HearingLine(d: director, l: director.listener, big: true)
            }.padding(compact ? 8 : 16).frame(maxWidth: 710).background(.black.opacity(solidOverlays ? 1 : 0.82), in: RoundedRectangle(cornerRadius: 16))
        }.padding(compact ? 8 : 12)
    }
}

private struct PreviewRate: View {
    @ObservedObject var frames: TetherFrames
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            if let image = frames.image, frames.stamp.duration(to: .now) < .seconds(2) {
                Text("\(String(image.width)) × \(String(image.height))" + (frames.fps > 0 ? "   \(frames.fps) fps" : ""))
                    .monospacedDigit()
            }
        }
    }
}

struct Viewer: View {
    @ObservedObject var frames: FrameStore
    let guides: Bool
    let portrait: Bool
    let hdmi: HDMI.Source?
    let messageInset: CGFloat
    @Environment(\.colorSchemeContrast) private var contrast

    static func portraitRect(in size: CGSize) -> CGRect {
        let width = min(size.width, size.height * 9 / 16)
        let height = width * 16 / 9
        return CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height)
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            if let image = frames.graded {
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fit)
                    .accessibilityLabel("Camera preview")
                    .overlay {
                        GeometryReader { geometry in
                            let full = CGRect(origin: .zero, size: geometry.size)
                            let crop = portrait ? Self.portraitRect(in: geometry.size) : full
                            if portrait {
                                Path { path in
                                    path.addRect(full)
                                    path.addRect(crop)
                                }.fill(.black.opacity(0.38), style: FillStyle(eoFill: true))
                                Path(crop).stroke(.white.opacity(0.8), lineWidth: 1)
                            }
                            if guides {
                                Path { path in
                                    for third in [CGFloat(1) / 3, CGFloat(2) / 3] {
                                        let x = crop.minX + crop.width * third
                                        let y = crop.minY + crop.height * third
                                        path.move(to: CGPoint(x: x, y: crop.minY))
                                        path.addLine(to: CGPoint(x: x, y: crop.maxY))
                                        path.move(to: CGPoint(x: crop.minX, y: y))
                                        path.addLine(to: CGPoint(x: crop.maxX, y: y))
                                    }
                                }.stroke(.white.opacity(contrast == .increased ? 0.85 : 0.35), lineWidth: 1)
                            }
                        }.allowsHitTesting(false)
                    }
            } else if let hdmi, hdmi.selectedAt.duration(to: .now) >= .seconds(2) {
                VStack(spacing: 8) {
                    Label("No HDMI picture", systemImage: "display.trianglebadge.exclamationmark")
                        .font(.title2.bold())
                    Text("Check the HDMI cable and camera output. In Monitor, rescan and select the input again.")
                        .frame(maxWidth: 400)
                }.multilineTextAlignment(.center).padding().padding(.top, messageInset)
            } else if hdmi == nil, case .phone = frames.stamp?.source {
                Label("Preview interrupted. Check Wi-Fi and Blackmagic Camera.", systemImage: "wifi.exclamationmark")
                    .multilineTextAlignment(.center).padding().padding(.top, messageInset)
            } else if hdmi == nil, frames.stamp != nil {
                Label("USB picture interrupted. Check the camera and cable.", systemImage: "cable.connector")
                    .multilineTextAlignment(.center).padding().padding(.top, messageInset)
            } else {
                Label("Waiting for a picture…", systemImage: "display").foregroundStyle(.secondary)
                    .padding(.top, messageInset)
            }
        }
    }
}

struct Prompter: View {
    let shot: Shot
    let since: Date?
    let height: CGFloat
    let layout: PrompterLayout
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    private var lines: some View {
        Text(shot.line).font(.system(size: min(layout.size, max(1, (height - 20) / 1.4)), weight: .medium))
            .lineSpacing(6).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 720)
            .scaleEffect(x: layout.mirrored ? -1 : 1, y: 1)
    }

    var body: some View {
        Group {
            if reduceMotion {
                ScrollView { lines }.id(shot.id)
                    .help("Reduce Motion is on. Scroll to read the rest of the shot.")
            } else {
                TimelineView(.animation(paused: since == nil)) { t in
                    let p = since.map { min(1, max(0, t.date.timeIntervalSince($0) / shot.duration)) } ?? 0
                    lines.visualEffect { c, g in c.offset(y: -max(0, g.size.height - (height - 20)) * p) }
                }
            }
        }
        .frame(maxWidth: 720).frame(height: max(1, height - 20), alignment: .top).clipped()
        .padding(.horizontal, 20).padding(.vertical, 10)
        .background(.black.opacity(reduceTransparency || contrast == .increased ? 1 : 0.6), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// Keep recorder warnings and Escape available regardless of the selected inspector.
struct ActivityRow: View {
    @EnvironmentObject private var assistants: MCPWorkspace
    @EnvironmentObject private var prompter: PrompterSession
    @ObservedObject var camera: Camera
    @ObservedObject var director: Director
    @ObservedObject var obs: OBS
    @ObservedObject var hdmi: HDMI
    @ObservedObject var ui: UIState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            let assistant = AssistantReviewActivityState.current(workspace: assistants, ui: ui)
            if assistant.isVisible {
                HStack(spacing: 8) {
                    Label(assistant.summary, systemImage: "bubble.left.and.bubble.right")
                        .lineLimit(1).layoutPriority(-1)
                    Spacer(minLength: 4)
                    assistantActions(assistant).layoutPriority(1)
                }.padding(.horizontal, 16).padding(.vertical, 6)
                Divider()
            }
            if let task = director.busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).frame(width: 16)
                    Text(task == "Recording" ? "Timed take" : task).lineLimit(1)
                    Spacer()
                    Button("Cancel task") { director.stopEverything() }
                        .keyboardShortcut(.escape, modifiers: [])
                }.padding(.horizontal, 16).padding(.vertical, 6)
                Divider()
            }
            if camera.recordingUnknown && !camera.busy {
                warning(camera.isPhone ? "Check recording on the phone. Stop there if it’s still recording."
                        : "Check the camera now. Stop on the body if it’s still recording.")
            }
            if obs.recordingUnknown && !obs.commandInFlight {
                warning("Check recording and streaming in OBS before continuing.")
            }
            if let unsaved = director.historyStore.unsavedStatus {
                HStack(spacing: 8) {
                    warningLabel(director.historyStore.unsavedActivityMessage ?? unsaved.activityMessage)
                    if unsaved == .needsAttention {
                        if director.hasFailedTakeLogsToRetry {
                            Button("Retry saving") { director.retryFailedTakeLogs() }
                                .disabled(!director.canRetryFailedTakeLogs)
                                .help(camera.demo && director.persists ?
                                      "Leave camera demo to retry live take logs." :
                                      "Retry up to 16 failed take logs in the background. Review any remaining warnings.")
                        }
                        Button("Details") { ui.show(.director) }
                            .accessibilityLabel("Review take-history warning")
                            .help("Review the take-history warning in Director")
                    }
                }.padding(.horizontal, 16).padding(.vertical, 7)
            }
            if let unsaved = prompter.settingsSaveStatus {
                HStack(spacing: 8) {
                    warningLabel(unsaved.activityMessage)
                    if unsaved == .needsAttention {
                        Button("Details") { ui.show(.prompter) }
                            .accessibilityLabel("Review prompter preferences warning")
                            .help("Review the prompter preferences warning")
                    }
                }.padding(.horizontal, 16).padding(.vertical, 7)
            }
            if let problem = hdmi.error {
                HStack(spacing: 8) {
                    warningLabel(problem)
                    Button("Dismiss") { hdmi.error = nil }
                }.padding(.horizontal, 16).padding(.vertical, 6)
            } else if hdmi.activeID != nil, let problem = camera.phoneError, !camera.showPhoneConnection {
                warning(problem)
            } else if hdmi.activeID != nil, !camera.usesTether, case .problem(let problem) = camera.link {
                warning(problem)
            } else if camera.usesTether, let problem = camera.tether.problem, hdmi.activeID != nil || camera.isReady {
                warning(problem)
            }
            if camera.isPhone, !camera.showPhoneConnection, let message = camera.phoneNotice {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle").frame(width: 16)
                    Text(message).lineLimit(2).help(message)
                    Spacer(minLength: 0)
                    Button("Dismiss") { camera.phones.notice = nil }
                }.padding(.horizontal, 16).padding(.vertical, 6)
                Divider()
            }
            if let note = director.activityNote, note.id != ui.dismissedNote {
                HStack(spacing: 8) {
                    Image(systemName: note.kind == .problem ? "exclamationmark.triangle.fill" : "info.circle")
                        .frame(width: 16)
                        .foregroundStyle(note.kind == .problem ? Color.orange : Color.secondary)
                    Text(note.text).lineLimit(2).help(note.text)
                    Spacer(minLength: 0)
                    Button("Notes") {
                        ui.show(.director)
                        DispatchQueue.main.async { ui.notesRequest += 1 }
                    }
                    Button {
                        ui.dismissedNote = note.id
                        if note.kind == .take { director.takeFeedback = nil }
                    } label: {
                        Label("Dismiss", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                            .frame(width: 20, height: 24).contentShape(Rectangle())
                    }.buttonStyle(.plain).help("Dismiss this note")
                }.padding(.horizontal, 16).padding(.vertical, 6)
                Divider()
            }
        }.font(.callout)
        .task(id: director.currentTakeNote?.id) {
            guard let id = director.currentTakeNote?.id else {
                director.takeFeedback = nil
                return
            }
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            if director.takeFeedback?.note.id == id { director.takeFeedback = nil }
        }
    }

    private func assistantActions(_ state: AssistantReviewActivityState) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                if state.canReview {
                    Button("Review assistant request", action: openAssistantReview)
                }
                if state.canViewUpdates {
                    Button("View assistant updates", action: openAssistantReview)
                }
            }.fixedSize()
            Menu("Assistant actions") {
                if state.canReview { Button("Review assistant request", action: openAssistantReview) }
                if state.canViewUpdates { Button("View assistant updates", action: openAssistantReview) }
            }.fixedSize()
        }
        .help("Open assistant review in the inspector without leaving recording controls")
        .accessibilityHint("Opens in the inspector. Recording controls remain available.")
    }

    private func openAssistantReview() {
        ui.openAssistantReview(clients: assistants.clients)
    }

    private func warning(_ message: String) -> some View {
        warningLabel(message).padding(.horizontal, 16).padding(.vertical, 7)
    }

    private func warningLabel(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).frame(width: 16)
            Text(message).lineLimit(3).help(message).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
