import AppKit
import CryptoKit
import StudioBridge
import StudioCore

/// Shared stills, setups and reviews belong only to this live socket.
@MainActor final class MCPConnection: Identifiable {
    let id: UUID
    let label: String
    var still: (source: FrameStore.Source, expires: ContinuousClock.Instant)?
    var scene: NamedScene?
    var sceneRef = UUID()
    var lastRequest = ""
    var snapshot: (id: String, expires: ContinuousClock.Instant, readings: MCPReadings)?
    var pending: Review?
    var outcomes: [String: AIJSON] = [:]
    var requests: [String: (digest: SHA256.Digest, id: String)] = [:]
    var recent: [ContinuousClock.Instant] = []

    struct Review {
        enum Action {
            case adjustments(MCPAdjustmentPlan, scene: UUID?)
            case draft(text: String, previous: String)
            case shotPlan(MCPShotPlan, revision: UUID)
        }
        let id: String
        let action: Action
        let expires: ContinuousClock.Instant
    }

    init(_ id: UUID, label: String) {
        self.id = id
        self.label = label
    }
}

private enum MCPPlanReviewError: Error {
    case disconnected, expired, busy, connectionUnverified
}

/// A save that may have installed a plan is not an ordinary failure or an
/// uncertain device adjustment. Never expose the underlying error to a client.
enum MCPPlanArchiveUncertainty {
    static let localStatus = "archive_unverified"
    static let message = "The saved shot plan may have changed. Reopen FX3 Director and inspect the plan before continuing."

    static func wireResult(for error: Error) -> AIJSON {
        if error is StudioStorage.ArchiveFile.WriteMayHaveChanged {
            return ["status": "outcome_unknown", "reason": "archive_unverified"]
        }
        return ["status": "failed"]
    }

    static func matches(_ result: AIJSON) -> Bool {
        result["status"] as? String == "outcome_unknown" && result["reason"] as? String == "archive_unverified"
    }

    static func localResult(for result: AIJSON, clientLabel: String) -> (status: String, message: String)? {
        guard matches(result) else { return nil }
        return (localStatus, "\(clientLabel): \(message)")
    }
}

/// A local, content-free notice for one completed review. The request ID is
/// the app-generated operation ID, never the caller's supplied request text.
struct MCPReviewOutcome: Identifiable, Equatable, Sendable {
    struct ID: Hashable, Sendable {
        let clientID: UUID
        let requestID: String
    }
    let id: ID
    let clientLabel: String
    let status: String
}

/// A temporary explanation for an approval that is still pending.
struct MCPReviewFeedback: Identifiable, Equatable, Sendable {
    let id: MCPReviewOutcome.ID
    let message: String
}

struct MCPReply {
    let result: AIJSON
    var error = false
    var jpeg: Data?

    static func failure(_ code: String, _ message: String) -> Self {
        .init(result: ["code": code, "message": message], error: true)
    }

    func encoded() -> Data {
        var body: AIJSON = ["result": result, "error": error]
        if let jpeg { body["jpeg"] = jpeg.base64EncodedString() }
        return (try? JSONSerialization.data(withJSONObject: body, options: .withoutEscapingSlashes)) ?? Data()
    }
}

/// The helper never receives the Store, device IDs or the local scene archive.
@MainActor final class MCPWorkspace: ObservableObject {
    let director: Director
    let reader: PrompterSession
    let demo: Bool
    @Published private(set) var clients: [MCPConnection] = []
    @Published private(set) var running = false
    @Published private(set) var problem: String?
    @Published private(set) var lastOutcome = ""
    @Published private(set) var reviewOutcomes: [MCPReviewOutcome] = []
    @Published private(set) var reviewFeedback: MCPReviewFeedback?
    private let socket: StudioSocketServer
    // Direct-receive tests have no socket. A nil override always uses the real
    // server probe, including in the app's simulated/demo mode.
    private let testPeerHealth: (@MainActor (UUID) -> Bool)?
    private var timer: Task<Void, Never>?
    private var applying = false
    private var attempts: [ContinuousClock.Instant] = []
    enum Pause { case screenLocked, inactiveSession, sleep }
    private var pauses = Set<Pause>()
    private var generation = UUID()
    private let defaults: UserDefaults?
    private static let preference = "studio.externalAssistants.enabled"
    private static let reviewOutcomeLimit = 64
    static let unavailable = MCPReply.failure("studio_unavailable", "Open FX3 Director → Studio → External assistants (MCP).")

    init(director: Director, reader: PrompterSession, preferences: UserDefaults? = nil,
         testPeerHealth: (@MainActor (UUID) -> Bool)? = nil, socket: StudioSocketServer? = nil) {
        self.director = director
        self.reader = reader
        self.testPeerHealth = testPeerHealth
        self.socket = socket ?? StudioSocketServer()
        demo = director.camera.simulatedOnly
        defaults = demo ? nil : preferences
    }

    var modeAllowed: Bool { demo || !director.camera.demo }
    var needsAttention: Bool { clients.contains { $0.pending != nil } }

    func dismissReviewOutcome(_ id: MCPReviewOutcome.ID) {
        reviewOutcomes.removeAll { $0.id == id }
    }

    /// Keep only bounded, generic results. Publish a single coherent array for
    /// each completion, even when an earlier result for this ID is superseded.
    private func rememberOutcome(_ client: MCPConnection, id: String, status: String) {
        let accepted = ["applied", "cancelled", "expired", "disconnected", "stale_snapshot",
                        "failed", "partial", "outcome_unknown", "busy", "permission_denied",
                        "connection_unverified", MCPPlanArchiveUncertainty.localStatus]
        let safeStatus = accepted.contains(status) ? status : "outcome_unknown"
        let key = MCPReviewOutcome.ID(clientID: client.id, requestID: id)
        if reviewFeedback?.id == key { reviewFeedback = nil }
        var next = reviewOutcomes.filter { $0.id != key }
        next.append(.init(id: key, clientLabel: client.label, status: safeStatus))
        if next.count > Self.reviewOutcomeLimit { next.removeFirst(next.count - Self.reviewOutcomeLimit) }
        reviewOutcomes = next
    }

    func openWindow() {
        if defaults?.bool(forKey: Self.preference) == true && !running && modeAllowed { enable() }
    }

    func enable() {
        guard !running, modeAllowed else { return }
        guard MCPSetup(demo: demo).verified else {
            problem = "Couldn’t verify the bundled StudioMCP helper. Rebuild or reinstall the app."
            return
        }
        let epoch = UUID()
        generation = epoch
        do {
            try socket.start(demo: demo, onRequest: { [weak self] id, data in
                guard let self, self.running, self.generation == epoch else { return Self.unavailable.encoded() }
                return await self.receive(id, data: data)
            }, onDisconnect: { [weak self] id in
                guard let self, self.generation == epoch else { return }
                self.remove(id)
            })
        } catch {
            problem = "Couldn’t open the local connection. Check for another open copy of FX3 Director, then try again."
            return
        }
        problem = nil
        running = true
        defaults?.set(true, forKey: Self.preference)
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
                guard let self, self.generation == epoch else { break }
                self.expire()
            }
        }
    }

    func stop(remember: Bool = false) {
        if remember { defaults?.set(false, forKey: Self.preference) }
        generation = UUID()
        running = false
        timer?.cancel()
        timer = nil
        let pending = clients.compactMap { client in client.pending.map { (client, $0.id) } }
        for (client, id) in pending {
            client.pending = nil
            client.outcomes[id] = ["id": id, "status": "cancelled", "mode": mode]
            rememberOutcome(client, id: id, status: "disconnected")
        }
        clients.removeAll()
        socket.stop()
        problem = nil
        if !pending.isEmpty {
            let labels = Array(Set(pending.map { $0.0.label })).sorted().joined(separator: ", ")
            lastOutcome = "\(labels): Pending requests cancelled when connections were turned off. Nothing was changed."
        }
    }

    // A helper can reconnect automatically. Keep reads paused until the Mac
    // is both awake and unlocked, even when the notifications overlap.
    func setPaused(_ reason: Pause, _ paused: Bool) {
        if paused {
            pauses.insert(reason)
            disconnectAll()
        } else {
            pauses.remove(reason)
        }
    }

    func disconnectAll() {
        for client in clients { disconnect(client) }
    }

    func disconnect(_ client: MCPConnection) {
        socket.disconnect(client.id)
        remove(client.id)
    }

    private func remove(_ id: UUID) {
        guard let index = clients.firstIndex(where: { $0.id == id }) else { return }
        let client = clients[index]
        if let review = client.pending {
            client.pending = nil
            client.outcomes[review.id] = ["id": review.id, "status": "cancelled", "mode": mode]
            rememberOutcome(client, id: review.id, status: "disconnected")
            lastOutcome = "\(client.label): Pending request cancelled on disconnect. Nothing was changed."
        }
        clients.remove(at: index)
    }

    func expire(now: ContinuousClock.Instant = .now) {
        for client in clients {
            if let pending = client.pending, pending.expires <= now { cancel(client, id: pending.id, status: "expired") }
            if let still = client.still, still.expires <= now || still.source != previewSource {
                client.still = nil
                objectWillChange.send()
            }
            if let scene = client.scene, !validScene(scene) { share(nil, with: client) }
        }
    }

    func share(_ scene: NamedScene?, with client: MCPConnection) {
        if let scene, !validScene(scene) { return }
        client.scene = scene
        client.sceneRef = UUID()
        if let review = client.pending, case .adjustments(_, .some) = review.action { cancel(client, id: review.id) }
        objectWillChange.send()
    }

    func allowStill(_ client: MCPConnection) {
        if let source = previewSource, active(client) {
            client.still = (source, .now + .seconds(30))
        }
        objectWillChange.send()
    }

    private func validScene(_ scene: NamedScene) -> Bool {
        director.sceneLibrary.problem == nil && director.sceneLibrary.scenes.contains(scene)
    }

    private func active(_ client: MCPConnection) -> Bool {
        modeAllowed && pauses.isEmpty && clients.contains { $0 === client }
    }

    func receive(_ id: UUID, data: Data) async -> Data {
        guard modeAllowed, data.count <= 512 * 1024,
              let message = try? JSONSerialization.jsonObject(with: data) as? AIJSON,
              let tool = message["tool"] as? String, let arguments = message["arguments"] as? AIJSON,
              let label = message["label"] as? String else { return Self.unavailable.encoded() }
        if tool == "_health", arguments.isEmpty {
            return MCPReply(result: ["healthy": true, "demo": demo]).encoded()
        }
        guard MCPTools.valid(tool, arguments: arguments) else {
            return MCPReply.failure("invalid_arguments", "Check the tool name and arguments.").encoded()
        }
        guard pauses.isEmpty else {
            return MCPReply.failure("studio_unavailable", "Return to the unlocked studio on the Mac.").encoded()
        }
        let name = label == "codex" ? "Codex" : label == "claude" ? "Claude Code" : "Local client"
        let reply = await handle(id, label: name, tool: tool, arguments: arguments)
        return await Task.detached { reply.encoded() }.value
    }

    private func handle(_ id: UUID, label: String, tool: String, arguments: AIJSON) async -> MCPReply {
        let now = ContinuousClock.now
        expire(now: now)
        let client: MCPConnection
        if let existing = clients.first(where: { $0.id == id }) {
            guard existing.label == label else { return .failure("permission_denied", "Reconnect with the original client.") }
            client = existing
        } else {
            attempts.removeAll { $0 + .seconds(60) < now }
            guard clients.count < 8, attempts.count < 20 else { return .failure("busy", "Too many connections. Try again later.") }
            attempts.append(now)
            client = MCPConnection(id, label: label)
            clients.append(client)
        }
        client.recent.removeAll { $0 + .seconds(1) < now }
        guard client.recent.count < 12 else { return .failure("busy", "Slow down and retry later.") }
        client.recent.append(now)
        if client.lastRequest != tool {
            client.lastRequest = tool
            objectWillChange.send()
        }
        do {
            switch tool {
            case "get_studio_status":
                return .init(result: status(client))
            case "get_camera_settings", "get_lights":
                if arguments["snapshotRef"] == nil { makeSnapshot(client) }
                guard let snapshot = client.snapshot, snapshot.expires > now,
                      (arguments["snapshotRef"] as? String ?? snapshot.id) == snapshot.id,
                      snapshot.readings.isCurrent(director) else { return Self.stale }
                var result = tool == "get_lights" ? snapshot.readings.lights() : snapshot.readings.cameraSettings()
                result["snapshotRef"] = snapshot.id
                result["mode"] = mode
                return .init(result: result)
            case "get_frame_stats", "get_preview_frame":
                return await preview(client, stats: tool == "get_frame_stats")
            case "compare_scene":
                guard let scene = sharedScene(client, arguments) else { return Self.noScene }
                return .init(result: try MCPReadings(director).compare(scene.recipe, director: director))
            case "get_operation_status":
                guard let key = arguments["id"] as? String, let outcome = client.outcomes[key] else {
                    return .failure("unknown_operation", "Check the request in the original connection.")
                }
                return .init(result: outcome)
            case "propose_adjustments", "propose_scene", "stage_prompter_draft", "stage_shot_plan":
                return try propose(client, tool, arguments)
            default: return .failure("invalid_arguments", "Unsupported request.")
            }
        } catch let error as MCPAdjustmentError {
            return .failure(error.code, error.localizedDescription)
        } catch {
            return .failure("invalid_arguments", "The studio cannot use these settings. Check the current readings.")
        }
    }

    private static let stale = MCPReply.failure("stale_snapshot", "Read the studio status and settings again.")
    private static let noScene = MCPReply.failure("permission_denied", "Share a setup with this client in External assistants and read status again.")
    private var mode: String { demo ? "simulated" : "live" }

    private func sharedScene(_ client: MCPConnection, _ args: AIJSON) -> NamedScene? {
        guard let scene = client.scene, args["sceneRef"] as? String == client.sceneRef.uuidString, validScene(scene) else { return nil }
        return scene
    }

    private func makeSnapshot(_ client: MCPConnection) {
        if let old = client.snapshot, old.expires > .now, old.readings.isCurrent(director) { return }
        client.snapshot = (UUID().uuidString, .now + .seconds(90), MCPReadings(director))
    }

    private var studioReadyToChange: Bool {
        !director.editsLocked && director.busy == nil && director.takeSince == nil &&
        !director.lighting.manualEditInProgress
    }

    private var canChange: Bool { !applying && studioReadyToChange }

    private func status(_ client: MCPConnection) -> AIJSON {
        makeSnapshot(client)
        let camera = director.camera, obs = director.obs
        func recording(_ ready: Bool, _ unknown: Bool, _ active: Bool) -> String {
            guard ready, !unknown else { return "unknown" }
            return active ? "recording" : "idle"
        }
        var device: AIJSON = ["model": client.snapshot?.readings.model ?? "Camera", "connected": camera.isReady,
                              "recording": recording(camera.isReady && camera.source.id != "gphoto",
                                                     camera.recordingUnknown, camera.recording)]
        if camera.isReady {
            device["batteryPercent"] = camera.battery
            device["minutesRemaining"] = camera.minutesLeft
        }
        var output: AIJSON = ["connected": obs.isReady,
                             "recording": recording(obs.isReady, obs.recordingUnknown, obs.recording)]
        if obs.isReady && !obs.recordingUnknown { output["streaming"] = obs.streaming }
        var prompter: AIJSON = ["state": reader.active ? (reader.frame?.paused == false ? "playing" : "paused") : "inactive"]
        if let destination = reader.destination {
            prompter["display"] = destination.rawValue
            prompter["content"] = reader.followsShots ? "director_shots" : "draft"
            if destination == .browser { prompter["connected"] = reader.web.connected }
        }
        let destination: String
        switch RecordingBarState(director).destination {
        case .card: destination = "camera_card"
        case .phone: destination = "phone"
        case .obs: destination = "obs"
        case .simulation: destination = "simulation"
        }
        var result: AIJSON = ["mode": mode, "camera": device, "obs": output, "prompter": prompter,
                              "destination": destination,
                              "preview": previewName, "lightCount": director.lighting.endpoints.count,
                              "adjustmentsLocked": !canChange || client.snapshot?.readings.changesLocked != false,
                              "reviewRequired": true, "statsAllowed": true,
                              "stillApproved": client.still != nil]
        result["snapshotRef"] = client.snapshot?.id
        if client.scene != nil { result["sceneRef"] = client.sceneRef.uuidString }
        return result
    }
}

extension MCPWorkspace {
    var previewSource: FrameStore.Source? {
        guard let stamp = director.frames.stamp, director.frames.live != nil else { return nil }
        let camera = director.camera
        switch stamp.source {
        case .simulated: guard demo else { return nil }
        case .usb(let id), .phone(let id):
            guard camera.isReady, camera.wantsLiveView, id == camera.sessionID,
                  !camera.recordingUnknown, !(camera.recording && camera.pausesPreviewForTake) else { return nil }
        case .hdmi: guard !camera.wantsLiveView else { return nil }
        }
        return stamp.source
    }

    private var previewName: String {
        switch previewSource {
        case .usb: return demo ? "simulated" : "usb"
        case .phone: return demo ? "simulated" : "phone"
        case .hdmi: return "hdmi"
        case .simulated: return "simulated"
        case nil: return "unavailable"
        }
    }

    private func preview(_ client: MCPConnection, stats: Bool) async -> MCPReply {
        let unavailable = MCPReply.failure("preview_unavailable", "No fresh preview from this source. Check the monitor in Studio.")
        guard let source = previewSource, let frame = director.frames.graded, let stamp = director.frames.stamp else { return unavailable }
        let name = previewName
        if stats {
            guard let values = FrameStats(frame) else { return unavailable }
            return .init(result: ["mode": mode, "source": name, "graded": true, "meanLuma": values.mean,
                                  "medianLuma": values.p50, "clippedPercent": values.clipped, "crushedPercent": values.crushed])
        }
        let grant = client.still
        client.still = nil
        objectWillChange.send()
        guard let grant, grant.source == source, grant.expires > .now else {
            return .failure("approval_required", "Choose Share one still for this connection in External assistants, then retry within 30 seconds.")
        }
        let jpeg = await Task.detached {
            let scale = min(1.0, 1280.0 / Double(max(frame.width, frame.height)))
            return StudioJPEG.encode(frame, width: CGFloat(Double(frame.width) * scale))
        }.value
        guard active(client), !Task.isCancelled, previewSource == source, grant.expires > .now,
              stamp.captured.duration(to: .now) < .seconds(2), let jpeg, jpeg.count <= 2 * 1024 * 1024 else { return unavailable }
        return .init(result: ["mode": mode, "source": name, "graded": true], jpeg: jpeg)
    }

    private func propose(_ client: MCPConnection, _ tool: String, _ args: AIJSON) throws -> MCPReply {
        guard let request = args["requestId"] as? String else { return Self.stale }
        let digest = SHA256.hash(data: try JSONSerialization.data(withJSONObject: [tool, args], options: .sortedKeys))
        if let prior = client.requests[request] {
            guard prior.digest == digest, let outcome = client.outcomes[prior.id] else {
                return .failure("duplicate_request", "Use a new request ID for a different change.")
            }
            return .init(result: outcome)
        }
        guard client.requests.count < 128 else { return .failure("busy", "Reconnect to start a new review session.") }
        guard canChange, client.pending == nil else { return .failure("busy", "Finish the current review or take first.") }
        let action: MCPConnection.Review.Action
        if tool == "stage_prompter_draft" {
            guard !reader.active, !reader.testing else { return .failure("busy", "End the reader and microphone test first.") }
            guard let text = args["text"] as? String, (try? PrompterPlayback(text: text)) != nil else {
                return .failure("invalid_arguments", "Provide a readable plain text draft.")
            }
            action = .draft(text: text, previous: reader.draft)
        } else if tool == "stage_shot_plan" {
            guard !reader.active, !reader.testing else { return .failure("busy", "End the reader and microphone test first.") }
            guard !director.scriptUnreadable else {
                return .failure("archive_unavailable", "The saved shot plan cannot be changed in this window. Reopen FX3 Director and inspect it before requesting a new review.")
            }
            guard let plan = MCPShotPlan(arguments: args) else {
                return .failure("invalid_arguments", "Check the shot plan and its limits.")
            }
            action = .shotPlan(plan, revision: director.scriptRevision)
        } else {
            guard let snapshot = client.snapshot, snapshot.id == args["snapshotRef"] as? String,
                  snapshot.expires > .now, snapshot.readings.isCurrent(director) else { return Self.stale }
            if tool == "propose_scene" {
                guard let scene = sharedScene(client, args) else { return Self.noScene }
                action = .adjustments(try snapshot.readings.scene(scene.recipe, director: director), scene: client.sceneRef)
            } else {
                action = .adjustments(try snapshot.readings.adjustments(args, director: director), scene: nil)
            }
        }
        let id = UUID().uuidString
        let outcome: AIJSON = ["id": id, "status": "pending_review", "mode": mode,
                               "message": "Choose Review assistant request beside studio activity in FX3 Director."]
        client.requests[request] = (digest, id)
        client.outcomes[id] = outcome
        client.pending = .init(id: id, action: action, expires: .now + .seconds(90))
        objectWillChange.send()
        return .init(result: outcome)
    }

    func cancel(_ client: MCPConnection, id: String, status: String = "cancelled") {
        guard client.pending?.id == id else { return }
        client.pending = nil
        client.outcomes[id] = ["id": id, "status": status, "mode": mode]
        rememberOutcome(client, id: id, status: status)
        lastOutcome = status == "expired"
            ? "\(client.label): Request expired. Nothing was changed."
            : "\(client.label): Request cancelled. Nothing was changed."
        objectWillChange.send()
    }

    /// Only a button on the Mac can reach this function. The button captures
    /// the exact review ID so a late click cannot approve its replacement.
    func accept(_ client: MCPConnection, id: String) async {
        guard active(client), let review = client.pending, review.id == id else { return }
        guard !Task.isCancelled else { cancel(client, id: id); return }
        guard review.expires > .now else { cancel(client, id: id, status: "expired"); return }
        guard canChange else {
            let message = "\(client.label): Finish the current action or take before applying."
            reviewFeedback = .init(id: .init(clientID: client.id, requestID: id), message: message)
            lastOutcome = message
            return
        }
        if case .shotPlan = review.action, reader.active || reader.testing {
            let message = "\(client.label): End the reader and microphone test before loading the shot plan."
            reviewFeedback = .init(id: .init(clientID: client.id, requestID: id), message: message)
            lastOutcome = message
            return
        }
        if reviewFeedback?.id == MCPReviewOutcome.ID(clientID: client.id, requestID: id) { reviewFeedback = nil }
        // Keep a plan review identifiable until its synchronous final commit
        // check. Other actions retain their existing in-flight behavior.
        if case .shotPlan = review.action {} else { client.pending = nil }
        applying = true
        defer { applying = false; objectWillChange.send() }
        client.outcomes[id] = ["id": id, "status": "applying", "mode": mode]
        lastOutcome = "\(client.label): Applying the reviewed request…"
        var outcome: AIJSON
        switch review.action {
        case .draft(let text, let previous):
            if reader.active || reader.testing || reader.draft != previous {
                outcome = ["status": "stale_snapshot"]
            } else {
                reader.draft = text
                reader.useDraft = true
                outcome = ["status": "applied", "characters": text.count]
            }
        case .adjustments(let plan, let ref):
            outcome = await plan.apply(director: director) { [weak self, weak client] in
                guard let self, let client, self.active(client) else { return false }
                guard let ref else { return true }
                return client.sceneRef == ref && client.scene.map(self.validScene) == true
            }
        case .shotPlan(let plan, let revision):
            outcome = applyShotPlan(plan, revision: revision, client: client, review: review)
            if client.pending?.id == id { client.pending = nil }
        }
        outcome["id"] = id
        outcome["mode"] = mode
        client.outcomes[id] = outcome
        let status = outcome["status"] as? String ?? "outcome_unknown"
        let key = MCPReviewOutcome.ID(clientID: client.id, requestID: id)
        let prior = reviewOutcomes.first { $0.id == key }?.status
        // A reentrant expiry or disconnect can remove a still-identifiable
        // plan review during its final save check, which then reports cancelled.
        // Retain the earlier, more specific cause unless the actual result differs.
        let retained: String
        let archive = MCPPlanArchiveUncertainty.localResult(for: outcome, clientLabel: client.label)
        if let archive { retained = archive.status }
        else if status == "failed", outcome["reason"] as? String == "connection_unverified" { retained = "connection_unverified" }
        else if status == "cancelled", let prior, prior == "disconnected" || prior == "expired" { retained = prior }
        else { retained = status }
        rememberOutcome(client, id: id, status: retained)
        if let archive {
            lastOutcome = archive.message
            return
        }
        switch outcome["status"] as? String {
        case "applied":
            if case .shotPlan = review.action { lastOutcome = "\(client.label): Loaded the reviewed shot plan." }
            else { lastOutcome = "\(client.label): Applied the reviewed changes." }
        case "partial", "outcome_unknown":
            lastOutcome = "\(client.label): Some changes could not be confirmed. Check the equipment before continuing."
        case "stale_snapshot": lastOutcome = "\(client.label): The setup, draft or shot plan changed. Request a new review."
        case "expired": lastOutcome = "\(client.label): Request expired. Nothing was changed."
        case "cancelled": lastOutcome = "\(client.label): Request cancelled. Nothing was changed."
        case "busy": lastOutcome = "\(client.label): The studio or reader became busy. Nothing was changed."
        case "failed" where outcome["reason"] as? String == "connection_unverified":
            lastOutcome = "\(client.label): Couldn’t verify the assistant connection. The shot plan was not changed; request a new review."
        default: lastOutcome = "\(client.label): Couldn’t complete the request. Check current readings and permissions."
        }
    }

    /// This has no suspension point: after the final review checks the Director
    /// compares and saves the archive before publishing the replacement.
    private func applyShotPlan(_ plan: MCPShotPlan, revision: UUID, client: MCPConnection,
                               review: MCPConnection.Review) -> AIJSON {
        do {
            let replacement = plan.makeScript()
            try director.replaceReviewedScript(replacement, expecting: revision) {
                guard !Task.isCancelled else { throw CancellationError() }
                guard self.active(client), client.pending?.id == review.id else { throw MCPPlanReviewError.disconnected }
                guard review.expires > .now else { throw MCPPlanReviewError.expired }
                guard self.studioReadyToChange, !self.reader.active, !self.reader.testing else { throw MCPPlanReviewError.busy }
                // This detects a close whose main-queue callback is still
                // pending. It is only a snapshot: a later close and the file
                // replacement cannot be ordered atomically.
                guard self.testPeerHealth?(client.id) ?? self.socket.peerIsHealthy(client.id) else {
                    throw MCPPlanReviewError.connectionUnverified
                }
            }
            return ["status": "applied", "shots": plan.shots.count]
        } catch is CancellationError {
            return ["status": "cancelled"]
        } catch let error as MCPPlanReviewError {
            switch error {
            case .disconnected: return ["status": "cancelled"]
            case .expired: return ["status": "expired"]
            case .busy: return ["status": "busy"]
            case .connectionUnverified: return ["status": "failed", "reason": "connection_unverified"]
            }
        } catch is StudioStorage.Conflict {
            return ["status": "stale_snapshot"]
        } catch let error as ShotPlanError {
            switch error {
            case .stale: return ["status": "stale_snapshot"]
            case .busy: return ["status": "busy"]
            case .unreadable, .invalid(_), .missingShot: return ["status": "failed"]
            }
        } catch {
            // A post-install verification failure may have changed the saved
            // archive even though the replacement was not published in memory.
            // Never send paths, proposal contents, or raw error descriptions.
            return MCPPlanArchiveUncertainty.wireResult(for: error)
        }
    }
}
