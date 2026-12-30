import SwiftUI

struct StudioMonitor: View {
    @ObservedObject var camera: Camera
    @ObservedObject var director: Director
    @ObservedObject var hdmi: HDMI
    @ObservedObject var obs: OBS
    @ObservedObject var ui: UIState

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                status
                if obs.isReady && !obs.recordingUnknown {
                    if obs.recording { Label("OBS recording", systemImage: "record.circle.fill").foregroundStyle(.red) }
                    if obs.streaming { Label("Live", systemImage: "dot.radiowaves.left.and.right").foregroundStyle(.red) }
                }
                Spacer()
                if director.listening {
                    Image(systemName: "mic.fill").accessibilityLabel("Director microphone enabled")
                }
                if let minutes = camera.minutesLeft {
                    Label("\(minutes) min on card", systemImage: "sdcard")
                }
                if let battery = camera.battery {
                    Label("\(battery)%", systemImage: Self.batterySymbol(battery))
                        .foregroundStyle(battery < 20 ? Color.orange : Color.white)
                        .accessibilityLabel("Camera battery \(battery) percent")
                }
            }
            .font(.callout.weight(.medium)).monospacedDigit().lineLimit(1)
            .padding(.horizontal, 16).frame(height: 34)
            ZStack {
                Color.black
                picture
                if let n = director.countdown {
                    Text("\(n)").font(.system(size: 140, weight: .semibold)).monospacedDigit()
                        .padding(.horizontal, 40).background(.black.opacity(0.7), in: Circle())
                        .accessibilityLabel("Countdown \(n)")
                } else if let question = director.ask {
                    direction(question)
                } else if ui.prompter, !director.directing, let shot = director.shot,
                          !shot.line.isEmpty, camera.isReady {
                    VStack {
                        Prompter(shot: shot, since: director.takeSince ?? camera.recordingSince)
                        Spacer()
                    }.padding(12)
                }
            }
            .clipped()
            HStack {
                Label(hdmi.activeID == nil ? "USB preview" : "HDMI preview", systemImage: "display")
                if camera.usesTether, camera.isReady, hdmi.activeID == nil {
                    PreviewRate(frames: camera.tether.frames)
                }
                Spacer()
                if camera.demo {
                    Text("Simulated camera")
                } else if !camera.isReady && hdmi.activeID != nil {
                    Text("Monitor only")
                } else if camera.isReady && !camera.canRecord && !director.uncertain && !camera.busy {
                    Text("Use the camera to record")
                } else if ui.portrait {
                    Text("9:16 guide only")
                }
            }
            .lineLimit(1).font(.caption).foregroundStyle(.white.opacity(0.78))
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
            Label("Camera disconnected", systemImage: "cable.connector")
        }
    }

    @ViewBuilder private var picture: some View {
        if hdmi.activeID == nil && !camera.isReady {
            CameraConnection(camera: camera, director: director, hdmi: hdmi)
        } else if hdmi.activeID == nil && camera.usesTether && camera.tether.transition != nil {
            ProgressView().controlSize(.small)
        } else if hdmi.activeID == nil && camera.recording && camera.pausesPreviewForTake {
            if !camera.recordingUnknown {
                VStack(spacing: 8) {
                    Label("USB preview paused", systemImage: "pause.circle").font(.title2.bold())
                    Text("Preview resumes when the camera confirms the stop.").foregroundStyle(.secondary)
                }.multilineTextAlignment(.center).padding()
            }
        } else if hdmi.activeID == nil && camera.usesTether && camera.tether.applying {
            ProgressView("Checking camera settings…")
        } else if hdmi.activeID == nil && !camera.supportsPreview {
            Text("USB preview unavailable. Choose an HDMI input in Monitor.").padding()
        } else {
            Viewer(frames: camera.frames, guides: ui.guides, portrait: ui.portrait)
        }
    }

    private func direction(_ prompt: String) -> some View {
        VStack {
            Spacer()
            VStack(spacing: 12) {
                ScrollView {
                    Text(prompt).font(.title.weight(.semibold)).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }.frame(maxHeight: 130)
                HStack {
                    Button("Done") { director.answer("Done") }.buttonStyle(.borderedProminent)
                    Button("I can’t do that") { director.answer("I can't do that") }
                    Button("Skip") { director.answer("Skip this one") }
                }.controlSize(.large)
                HearingLine(d: director, l: director.listener, big: true)
            }.padding(16).frame(maxWidth: 710).background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 16))
        }.padding(12)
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
                                }.stroke(.white.opacity(0.35), lineWidth: 1)
                            }
                        }.allowsHitTesting(false)
                    }
            } else {
                Label("Waiting for a picture…", systemImage: "display").foregroundStyle(.secondary)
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

/// Keep recorder warnings and Escape available regardless of the selected inspector.
struct ActivityRow: View {
    @ObservedObject var camera: Camera
    @ObservedObject var director: Director
    @ObservedObject var obs: OBS
    @ObservedObject var hdmi: HDMI
    @ObservedObject var ui: UIState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let task = director.busy {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(task == "Recording" ? "Timed take" : task).lineLimit(1)
                    Spacer()
                    Button("Cancel task") { director.stopEverything() }
                        .keyboardShortcut(.escape, modifiers: [])
                }.padding(.horizontal, 16).padding(.vertical, 6)
                Divider()
            }
            if camera.recordingUnknown && !camera.busy {
                warning("Check the camera now. Stop on the body if it’s still recording.")
            }
            if obs.recordingUnknown && !obs.commandInFlight {
                warning("Check recording and streaming in OBS before continuing.")
            }
            if let problem = hdmi.error {
                HStack {
                    warning(problem)
                    Button("Dismiss") { hdmi.error = nil }.padding(.trailing)
                }
            } else if camera.usesTether, let problem = camera.tether.problem, hdmi.activeID != nil || camera.isReady {
                warning(problem)
            } else if let note = director.notes.last, note.id != ui.dismissedNote, note.kind != .you,
                      note.kind == .problem || (director.busy == nil && !director.isRecording) {
                HStack {
                    Image(systemName: note.kind == .problem ? "exclamationmark.triangle.fill" : "info.circle")
                        .foregroundStyle(note.kind == .problem ? Color.orange : Color.secondary)
                    Text(note.text).lineLimit(2).help(note.text)
                    Spacer(minLength: 0)
                    Button("Notes") {
                        ui.show(.director)
                        DispatchQueue.main.async { ui.notesRequest += 1 }
                    }
                    Button { ui.dismissedNote = note.id } label: {
                        Label("Dismiss", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                    }.buttonStyle(.plain)
                }.padding(.horizontal, 16).padding(.vertical, 6)
                Divider()
            }
        }.font(.callout)
    }

    private func warning(_ message: String) -> some View {
        Label {
            Text(message).lineLimit(3).help(message).frame(maxWidth: .infinity, alignment: .leading)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }.padding(.horizontal, 16).padding(.vertical, 7)
    }
}
