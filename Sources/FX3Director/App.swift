import SwiftUI
import AVFoundation
import StudioBridge

@MainActor final class Store: ObservableObject {
    let frames = FrameStore()
    let camera: Camera, hdmi: HDMI, director: Director, amaran = Amaran()
    let prompter: PrompterSession
    let assistants: MCPWorkspace
    init(assistantSocket: StudioSocketServer? = nil) {
        let offline = StudioStorage.offline
        camera = Camera(frames: frames, simulatedOnly: offline,
                        phones: offline ? nil : BlackmagicPhones(defaults: .standard))
        hdmi = HDMI(camera: camera)
        director = Director(camera: camera, frames: frames, amaran: amaran)
        prompter = PrompterSession(director: director, directory: offline ? nil : StudioStorage.directory)
        assistants = MCPWorkspace(director: director, reader: prompter, preferences: .standard, socket: assistantSocket)
    }
}

@main struct Main {
    @MainActor static func main() {
        setvbuf(stdout, nil, _IOLBF, 0)
        if CommandLine.arguments.contains("--mcptest") {
            // Path validation cannot atomically prevent a same-user process
            // from redirecting bind/connect to an ordinary studio socket.
            // Fail before creating a store, socket directory or child process.
            print("FAIL  --mcptest is unavailable until its test transport is isolated from socket-path replacement.")
            exit(1)
        }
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
                .environmentObject(store.prompter)
                .environmentObject(store.assistants)
                .frame(minWidth: 960, minHeight: 610)
                .onAppear {
                    NSApp.setActivationPolicy(.regular); NSApp.activate()
                    store.assistants.openWindow()
                    tether.director = store.director
                    tether.prompter = store.prompter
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
                    store.assistants.stop()
                    store.prompter.end(resumeDirector: false)
                    store.director.lighting.shutdown()
                    store.director.listening = false
                }
                .onDisappear {
                    store.assistants.stop()
                    store.prompter.end(resumeDirector: false)
                    if store.camera.usesTether && !store.camera.demo && store.director.busy == nil { store.camera.disconnect() }
                }
        }
        .defaultSize(width: 1280, height: 800)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            StudioCommands()
            RecordingCommands()
        }
        LEDLYDWindow(lighting: store.director.lighting, camera: store.camera)
    }
}

enum InspectorSection: String, CaseIterable, Identifiable {
    case studio = "Studio", lights = "Lights", director = "Director", output = "Output", prompter = "Prompter"
    var id: Self { self }
}

/// Remember display choices only. Drafts, dialogs and notes belong to this window.
@MainActor final class UIState: ObservableObject {
    private enum Key {
        static let guides = "workspace.guides", portrait = "workspace.portrait", prompter = "workspace.prompter"
        static let inspector = "workspace.inspector", section = "workspace.section"
    }
    private let defaults: UserDefaults?
    private var writable: UserDefaults?
    private var inspectorBeforeAssistantReview: Bool?
    private var changingInspectorForAssistantReview = false
    private var assistantReviewAfterSettings: AssistantReviewSession?
    private(set) var previousSettingsSection = InspectorSection.studio
    // Drafts and disclosure state are window-local and never persisted. Keep
    // rehearsal separate so returning to live cannot expose a demo draft.
    private let liveChecklist = ChecklistViewState()
    private let demoChecklist = ChecklistViewState()
    func checklistState(demo: Bool) -> ChecklistViewState {
        demo ? demoChecklist : liveChecklist
    }
    @Published var guides = true { didSet { writable?.set(guides, forKey: Key.guides) } }
    @Published var portrait = false { didSet { writable?.set(portrait, forKey: Key.portrait) } }
    @Published var prompter = true { didSet { writable?.set(prompter, forKey: Key.prompter) } }
    @Published var ask = ""
    @Published var wledAddress = ""
    @Published var showLibrary = false {
        didSet { if showLibrary { closeAssistantReview() } }
    }
    var libraryAction = LibraryAction.browse

    func openLibrary(_ action: LibraryAction = .browse) {
        libraryAction = action
        showLibrary = true
    }
    @Published var showAssistants = false {
        didSet { if showAssistants { closeAssistantReview() } }
    }
    @Published var colourReplacement: CameraSource?
    @Published var replacingScript: Script?
    @Published private(set) var reviewingAssistants = false
    @Published private(set) var assistantReviews = AssistantReviewSession()
    @Published private(set) var assistantReviewWatch = AssistantReviewSession()
    @Published var inspector = true {
        didSet {
            if !changingInspectorForAssistantReview {
                if reviewingAssistants {
                    // A user or the system explicitly hid the inspector. Do not
                    // resurrect the temporary review on the next opening.
                    if !inspector {
                        discardAssistantReview()
                        writable?.set(false, forKey: Key.inspector)
                    }
                } else {
                    writable?.set(inspector, forKey: Key.inspector)
                }
            }
        }
    }
    @Published var section = InspectorSection.studio {
        didSet {
            if section == .prompter {
                if oldValue != .prompter { previousSettingsSection = oldValue }
            } else {
                writable?.set(section.rawValue, forKey: Key.section)
            }
        }
    }
    @Published var notesRequest = 0
    @Published var dismissedNote: UUID?
    func isShowing(_ section: InspectorSection) -> Bool {
        inspector && !reviewingAssistants && self.section == section
    }
    var isShowingPrompter: Bool { isShowing(.prompter) }
    var shouldMountStudioInspector: Bool {
        !reviewingAssistants || inspectorBeforeAssistantReview == true
    }

    func recordingShortcutsAllowed(phoneConnection: Bool) -> Bool {
        !showLibrary && !phoneConnection && !showAssistants
    }

    init(defaults: UserDefaults? = nil, offline: Bool = StudioStorage.offline,
         demo: Bool = CommandLine.arguments.contains("--demo")) {
        self.defaults = offline || demo ? nil : defaults
        if demo { section = .lights }
        setDemo(demo)
    }

    /// The in-app rehearsal can change the monitor without replacing the real layout.
    func setDemo(_ demo: Bool) {
        closeAssistantReview()
        assistantReviewAfterSettings = nil
        writable = nil
        colourReplacement = nil
        replacingScript = nil
        guard !demo, let defaults else { return }
        guides = defaults.object(forKey: Key.guides) as? Bool ?? true
        portrait = defaults.object(forKey: Key.portrait) as? Bool ?? false
        prompter = defaults.object(forKey: Key.prompter) as? Bool ?? true
        inspector = defaults.object(forKey: Key.inspector) as? Bool ?? true
        let saved = defaults.string(forKey: Key.section).flatMap(InspectorSection.init(rawValue:)) ?? .studio
        section = saved == .prompter ? .studio : saved
        writable = defaults
    }

    func show(_ section: InspectorSection) {
        // A deliberate navigation replaces the temporary review rather than
        // changing the section that its Close button would restore.
        if reviewingAssistants { discardAssistantReview() }
        self.section = section
        inspector = true
    }

    func togglePrompter() {
        show(isShowingPrompter ? previousSettingsSection : .prompter)
    }

    /// Review is a temporary inspector overlay, not a saved display choice.
    func openAssistantReview(clients: [MCPConnection]) {
        openAssistantReview(clients: clients, captured: nil)
    }

    private func openAssistantReview(clients: [MCPConnection], captured: AssistantReviewSession?) {
        if reviewingAssistants {
            var session = assistantReviews
            let watched = session.include(assistantReviewWatch.unresolved())
            let included = captured.map { session.include($0) } ?? false
            let added = session.capture(clients)
            if watched || included || added { assistantReviews = session }
            return
        }
        var session = assistantReviewWatch.unresolved()
        if let captured { session.include(captured) }
        session.capture(clients)
        assistantReviews = session
        inspectorBeforeAssistantReview = inspector
        reviewingAssistants = true
        changingInspectorForAssistantReview = true
        inspector = true
        changingInspectorForAssistantReview = false
    }

    func captureAssistantReviews(_ clients: [MCPConnection]) {
        guard reviewingAssistants else { return }
        var session = assistantReviews
        if session.capture(clients) { assistantReviews = session }
    }

    func reconcileAssistantReviewOutcomes(_ outcomes: [MCPReviewOutcome]) {
        var watch = assistantReviewWatch
        if watch.removeCompleted(outcomes) { assistantReviewWatch = watch }
        var session = assistantReviews
        if session.removeCompleted(outcomes) { assistantReviews = session }
    }

    /// Capture identities before dismissing the settings sheet. A request may
    /// expire or disconnect before the sheet's dismissal animation finishes.
    func prepareAssistantReviewAfterSettings(clients: [MCPConnection]) {
        var session = AssistantReviewSession()
        session.capture(clients)
        assistantReviewAfterSettings = session
    }

    func assistantSettingsDidClose(clients: [MCPConnection]) {
        guard let captured = assistantReviewAfterSettings else { return }
        assistantReviewAfterSettings = nil
        openAssistantReview(clients: clients, captured: captured)
    }

    func closeAssistantReview() {
        guard reviewingAssistants else { return }
        let previous = inspectorBeforeAssistantReview ?? inspector
        discardAssistantReview()
        changingInspectorForAssistantReview = true
        inspector = previous
        changingInspectorForAssistantReview = false
    }

    private func discardAssistantReview() {
        // A click may start applying just after the inspector closes. Retain
        // only unresolved identities until their final workspace outcomes arrive.
        var watch = assistantReviewWatch.unresolved()
        watch.include(assistantReviews.unresolved())
        assistantReviewWatch = watch
        reviewingAssistants = false
        inspectorBeforeAssistantReview = nil
        assistantReviews = AssistantReviewSession()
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
            Button("External assistants (MCP)…") { workspace?.showAssistants = true }
                .disabled(workspace == nil)
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var assistants: MCPWorkspace
    @EnvironmentObject private var prompter: PrompterSession
    @StateObject private var reader = PrompterWindow()
    @ObservedObject var camera: Camera
    @ObservedObject var director: Director
    @ObservedObject var hdmi: HDMI
    @ObservedObject var obs: OBS
    @StateObject private var ui = UIState(defaults: .standard)

    var body: some View {
        VStack(spacing: 0) {
            StudioMonitor(camera: camera, director: director, hdmi: hdmi, obs: obs, ui: ui)
            ActivityRow(camera: camera, director: director, obs: obs, hdmi: hdmi, ui: ui)
            if !camera.settings.isEmpty {
                ExposureStrip(camera: camera, director: director, obs: obs, ui: ui)
                Divider()
            }
            RecordingBar(camera: camera, director: director, obs: obs,
                         allowShortcuts: ui.recordingShortcutsAllowed(phoneConnection: camera.showPhoneConnection)) {
                ui.show(.output)
            }
        }
        .frame(minWidth: 555, minHeight: 480)
        .focusedSceneObject(ui)
        .onChange(of: prompter.destination) {
            if prompter.destination == .window { reader.show(prompter) }
            else { reader.close() }
        }
        .onDisappear { reader.close() }
        .onChange(of: camera.demo, initial: true) {
            ui.setDemo(camera.demo)
            prompter.setDemo(camera.demo)
            if !assistants.modeAllowed { assistants.stop() }
            else { assistants.openWindow() }
        }
        .onChange(of: camera.showPhoneConnection) {
            if camera.showPhoneConnection { ui.closeAssistantReview() }
        }
        .onReceive(assistants.$reviewOutcomes) { ui.reconcileAssistantReviewOutcomes($0) }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidResignActiveNotification)) { _ in
            assistants.setPaused(.inactiveSession, true)
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidBecomeActiveNotification)) { _ in
            assistants.setPaused(.inactiveSession, false)
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
            assistants.setPaused(.sleep, true)
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            assistants.setPaused(.sleep, false)
        }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsLocked"))
            .receive(on: RunLoop.main)) { _ in assistants.setPaused(.screenLocked, true) }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsUnlocked"))
            .receive(on: RunLoop.main)) { _ in assistants.setPaused(.screenLocked, false) }
        .onChange(of: director.shot) { prompter.syncShot() }
        .onChange(of: director.shotScrollStart) { prompter.syncShot() }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)
            .receive(on: RunLoop.main)) { notification in
                if let device = notification.object as? AVCaptureDevice {
                    hdmi.disconnected(device.uniqueID)
                }
            }
        .inspector(isPresented: $ui.inspector) {
            ZStack {
                // Keep an already-open inspector mounted, but don't create its
                // controls or run their onAppear actions just to review a request.
                if ui.shouldMountStudioInspector {
                    StudioInspector(d: director, camera: camera, obs: obs, ui: ui, prompter: prompter,
                                    hasPreview: camera.isReady || hdmi.activeID != nil)
                        .opacity(ui.reviewingAssistants ? 0 : 1)
                        .disabled(ui.reviewingAssistants)
                        .allowsHitTesting(!ui.reviewingAssistants)
                        .accessibilityHidden(ui.reviewingAssistants)
                }
                if ui.reviewingAssistants {
                    MCPReviewInspector(workspace: assistants, ui: ui)
                }
            }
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
                Button {
                    ui.togglePrompter()
                } label: {
                    Label(ui.isShowingPrompter ? "Back to \(ui.previousSettingsSection.rawValue)" : "Prompter",
                          systemImage: prompterIcon)
                        .labelStyle(.titleAndIcon)
                        .help(prompterHelp)
                        .accessibilityHint(prompterHelp)
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button { ui.openLibrary() } label: {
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
            BlackmagicConnectionView(camera: camera)
        }
        .sheet(isPresented: $ui.showLibrary) {
            StudioLibraryView(director: director, library: director.sceneLibrary, lighting: director.lighting,
                              camera: camera, obs: obs, action: ui.libraryAction)
        }
        .sheet(isPresented: $ui.showAssistants, onDismiss: {
            ui.assistantSettingsDidClose(clients: assistants.clients)
        }) {
            MCPPanel(workspace: assistants, library: director.sceneLibrary, onReview: {
                ui.prepareAssistantReviewAfterSettings(clients: assistants.clients)
            })
        }
    }

    private var prompterIcon: String {
        if prompter.active && prompter.problem != nil { return "exclamationmark.triangle" }
        return prompter.active ? "text.viewfinder" : "text.alignleft"
    }

    private var prompterHelp: String {
        if ui.isShowingPrompter {
            return prompter.active ? "Return to the previous tab and keep the reader running" : "Return to the previous tab"
        }
        if prompter.active { return prompter.problem ?? "Show prompter controls" }
        return "Show shot lines or read a separate script"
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
                if !camera.demo {
                    if camera.isPhone, let text = camera.phoneStorageProblem ?? camera.phoneNotice {
                        Text(text)
                    }
                    if camera.isReady && !camera.recordingUnknown {
                        Button("Disconnect") { camera.disconnect() }
                    } else {
                        Button(camera.connectTitle) {
                            camera.reconnect()
                        }.disabled(camera.connecting)
                        if camera.retryPhone != nil {
                            Button(camera.recordingUnknown ? "Update phone details…" : "Saved phones…") {
                                camera.choosePhone()
                            }.disabled(camera.connecting)
                        }
                    }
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
