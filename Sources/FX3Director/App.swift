import SwiftUI
import AVFoundation

@MainActor final class Store: ObservableObject {
    let frames = FrameStore()
    let camera: Camera, hdmi: HDMI, director: Director, amaran = Amaran()
    init() {
        camera = Camera(frames: frames, simulatedOnly: StudioStorage.offline)
        hdmi = HDMI(camera: camera)
        director = Director(camera: camera, frames: frames, amaran: amaran)
    }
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
            RootView(camera: store.camera, director: store.director, hdmi: store.hdmi, obs: store.director.obs)
                .frame(minWidth: 960, minHeight: 610)
                .onAppear {
                    NSApp.setActivationPolicy(.regular); NSApp.activate()
                    guard tether.camera == nil else { return }
                    tether.camera = store.camera
                    let demo = StudioStorage.offline
                    let fuji = CommandLine.arguments.contains("--fujifilm")
                    store.camera.onDetected = { [weak director = store.director, weak hdmi = store.hdmi] in
                        guard let hdmi, hdmi.activeID == nil else { return }
                        director?.select(.fuji, hdmi: hdmi, connect: false)
                    }
                    if fuji {
                        store.director.select(.fuji, hdmi: store.hdmi, demo: demo, connect: demo)
                    } else if demo { store.camera.startDemo() } else { store.camera.discover() }
                    if !demo { store.amaran.start() }
                    if demo && CommandLine.arguments.contains("--demo") {
                        Task { await store.director.lighting.prepareDemoLights() }
                    }
                    store.director.watchLoop()
                    if !fuji || demo { Tests.snapshotIfAsked() }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    store.director.lighting.shutdown()
                    store.director.listener.close()
                }
                .onDisappear {
                    if store.camera.usesTether && store.director.busy == nil { store.camera.disconnect() }
                }
        }
        .defaultSize(width: 1280, height: 800)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            StudioCommands()
            RecordingCommands()
        }
        LEDLYDWindow(lighting: store.director.lighting)
    }
}

enum InspectorSection: String, CaseIterable, Identifiable {
    case studio = "Studio", lights = "Lights", director = "Director", output = "Output"
    var id: Self { self }
}

/// The main window owns drafts and selection, even while the inspector is closed.
@MainActor final class UIState: ObservableObject {
    @Published var guides = true
    @Published var portrait = false
    @Published var prompter = true
    @Published var ask = ""
    @Published var wledAddress = ""
    @Published var showLibrary = false
    @Published var inspector = true
    @Published var section: InspectorSection = CommandLine.arguments.contains("--demo") ? .lights : .studio
    @Published var notesRequest = 0
    @Published var dismissedNote: UUID?

    func show(_ section: InspectorSection) {
        self.section = section
        inspector = true
    }
}

struct StudioCommands: Commands {
    @FocusedObject private var workspace: UIState?
    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Divider()
            Button(workspace?.inspector == true ? "Hide Inspector" : "Show Inspector") {
                workspace?.inspector.toggle()
            }.keyboardShortcut("i", modifiers: [.command, .option]).disabled(workspace == nil)
            ForEach(Array(InspectorSection.allCases.enumerated()), id: \.element) { index, section in
                Button("Show \(section.rawValue)") { workspace?.show(section) }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: [.command, .option])
                    .disabled(workspace == nil)
            }
        }
    }
}

struct RootView: View {
    @ObservedObject var camera: Camera
    @ObservedObject var director: Director
    @ObservedObject var hdmi: HDMI
    @ObservedObject var obs: OBS
    @StateObject private var ui = UIState()

    var body: some View {
        VStack(spacing: 0) {
            StudioMonitor(camera: camera, director: director, hdmi: hdmi, obs: obs, ui: ui)
            ActivityRow(camera: camera, director: director, obs: obs, hdmi: hdmi, ui: ui)
            if !camera.settings.isEmpty {
                ExposureStrip(camera: camera, director: director, obs: obs, ui: ui)
                Divider()
            }
            RecordingBar(camera: camera, director: director, obs: obs, allowShortcuts: !ui.showLibrary && !camera.showPhoneConnection) {
                ui.show(.output)
            }
        }
        .frame(minWidth: 555, minHeight: 480)
        .focusedSceneObject(ui)
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)
            .receive(on: RunLoop.main)) { notification in
                if let device = notification.object as? AVCaptureDevice {
                    hdmi.disconnected(device.uniqueID)
                }
            }
        .inspector(isPresented: $ui.inspector) {
            StudioInspector(d: director, camera: camera, obs: obs, ui: ui)
                .inspectorColumnWidth(min: 340, ideal: 368, max: 400)
        }
        .toolbar {
            ToolbarItem(placement: .navigation) { cameraMenu }
            ToolbarItemGroup(placement: .principal) {
                monitorMenu
                Menu {
                    Toggle("Rule of thirds", isOn: $ui.guides)
                    Toggle("Centred 9:16 guide", isOn: $ui.portrait)
                    Divider()
                    Button("Hide all guides") { ui.guides = false; ui.portrait = false }
                } label: {
                    Label(ui.portrait ? "9:16 guide" : "Guides", systemImage: ui.portrait ? "rectangle.portrait" : "grid")
                        .labelStyle(.titleAndIcon)
                }.help("Framing guides only change the monitor")
                if let shot = director.shot, !shot.line.isEmpty {
                    Toggle(isOn: $ui.prompter) {
                        Label("Prompter", systemImage: "text.alignleft").labelStyle(.titleAndIcon)
                    }.help("Show the selected shot’s lines over the picture")
                } else {
                    Button { ui.show(.director) } label: {
                        Label("Prompter", systemImage: "text.alignleft").labelStyle(.titleAndIcon)
                    }.help("Open Director to choose a shot with lines for the prompter")
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button { ui.showLibrary = true } label: {
                    Label("Scenes", systemImage: "rectangle.stack").labelStyle(.titleAndIcon)
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .help("Scenes and equipment profiles")
                .disabled(director.libraryLocked)
                Button { ui.inspector.toggle() } label: {
                    Label(ui.inspector ? "Hide inspector" : "Show inspector", systemImage: "sidebar.right")
                }.help("Show or hide the inspector (Option-Command-I)")
            }
        }
        .sheet(isPresented: $camera.showPhoneConnection) {
            BlackmagicConnectionView { host, password in
                camera.connectPhone(host: host, password: password)
            }
        }
        .sheet(isPresented: $ui.showLibrary) {
            StudioLibraryView(director: director, library: director.sceneLibrary, lighting: director.lighting, camera: camera, obs: obs)
        }
    }

    private var cameraMenu: some View {
        Menu {
            ForEach(CameraSource.allCases) { source in
                Button {
                    director.select(source, hdmi: hdmi, demo: camera.demo, connect: camera.demo)
                } label: {
                    if source == camera.source { Label(source.rawValue, systemImage: "checkmark") }
                    else { Text(source.rawValue) }
                }
                .disabled(director.editsLocked || (camera.demo && !source.supportsDemo))
            }
            if !camera.simulatedOnly {
                Divider()
                if camera.isReady && !camera.recordingUnknown {
                    Button("Disconnect") { camera.disconnect() }
                } else {
                    Button(camera.connectTitle) {
                        camera.reconnect()
                    }.disabled(camera.connecting)
                }
                if camera.supportsDemo {
                    Button(camera.demo ? "Leave demo" : "Try demo") {
                        director.select(camera.source, hdmi: hdmi, demo: !camera.demo, connect: !camera.demo)
                    }.disabled(director.editsLocked)
                }
            }
        } label: {
            Label(camera.source.rawValue + (camera.demo ? " · Demo" : ""), systemImage: "camera")
                .labelStyle(.titleAndIcon).fontWeight(.semibold)
        }
        .disabled(director.busy != nil || camera.busy || director.isRecording)
    }

    private var monitorMenu: some View {
        let canSwitch = !camera.busy && !director.recorderBusy && !director.uncertain &&
            !obs.active && !obs.commandInFlight && (director.busy == nil || director.runningTake != nil)
        return Menu {
            Button(camera.previewTransport + " from " + camera.source.rawValue) { hdmi.useUSB() }
                .disabled(!canSwitch || (hdmi.activeID == nil && !camera.supportsPreview))
            if !camera.simulatedOnly {
                ForEach(hdmi.devices, id: \.uniqueID) { device in
                    Button("HDMI · \(device.localizedName)") {
                        Task { await hdmi.use(device) }
                    }.disabled(!canSwitch)
                }
                Divider()
                Button("Rescan inputs") { hdmi.rescan() }
                if !canSwitch {
                    Text("Wait for the current task or OBS output to finish before switching inputs.")
                }
            }
        } label: {
            Label(hdmi.activeID == nil ? "Monitor · " + camera.previewTransport : "Monitor · HDMI", systemImage: "display")
                .labelStyle(.titleAndIcon)
        }
        .help("Choose a preview input independently of the recorder")
    }
}

extension Director {
    var libraryLocked: Bool { (camera.demo && persists) || editsLocked || busy != nil }
}
