import AppKit
import CryptoKit
import StudioBridge
import StudioCore

/// Approval belongs to this live socket, never to a self-reported client name.
@MainActor final class MCPConnection: Identifiable {
    let id: UUID
    let code: String
    let label: String
    var approved = false
    var stats = false
    var still: (source: FrameStore.Source, expires: ContinuousClock.Instant)?
    var scene: NamedScene?
    var sceneRef = UUID()
    var lastRequest = ""
    var snapshot: (id: String, expires: ContinuousClock.Instant, readings: MCPReadings)?
    var pending: Review?
    var outcomes: [String: AIJSON] = [:]
    var requests: [String: (digest: SHA256.Digest, id: String)] = [:]
    let deadline = ContinuousClock.now + .seconds(90)
    var recent: [ContinuousClock.Instant] = []

    struct Review {
        enum Action {
            case adjustments(MCPAdjustmentPlan, scene: UUID?)
            case draft(text: String, previous: String)
        }
        let id: String
        let action: Action
        let expires: ContinuousClock.Instant
    }

    init(_ id: UUID, label: String, code: String) {
        self.id = id
        self.label = label
        self.code = code
    }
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
    private let socket = StudioSocketServer()
    private var timer: Task<Void, Never>?
    private var applying = false
    private var attempts: [ContinuousClock.Instant] = []
    private var generation = UUID()
    private let defaults: UserDefaults?
    private static let preference = "studio.externalAssistants.enabled"
    static let unavailable = MCPReply.failure("studio_unavailable", "Open FX3 Director → Studio → External assistants (MCP).")

    init(director: Director, reader: PrompterSession, preferences: UserDefaults? = nil) {
        self.director = director
        self.reader = reader
        demo = director.camera.simulatedOnly
        defaults = demo ? nil : preferences
    }

    var modeAllowed: Bool { demo || !director.camera.demo }
    var approvedCount: Int { clients.filter(\.approved).count }
    var needsAttention: Bool { clients.contains { !$0.approved || $0.pending != nil } }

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
        clients.removeAll()
        socket.stop()
        problem = nil
        lastOutcome = ""
    }

    func revokeAll() {
        for client in clients { revoke(client) }
    }

    func revoke(_ client: MCPConnection) {
        socket.disconnect(client.id)
        remove(client.id)
    }

    private func remove(_ id: UUID) {
        guard let index = clients.firstIndex(where: { $0.id == id }) else { return }
        clients[index].approved = false
        clients[index].pending = nil
        clients.remove(at: index)
    }

    func expire(now: ContinuousClock.Instant = .now) {
        for client in clients {
            if !client.approved && client.deadline <= now { revoke(client); continue }
            if let pending = client.pending, pending.expires <= now { cancel(client, id: pending.id, status: "expired") }
            if let still = client.still, still.expires <= now || still.source != previewSource {
                client.still = nil
                objectWillChange.send()
            }
            if let scene = client.scene, !validScene(scene) { share(nil, with: client) }
        }
    }

    func approve(_ client: MCPConnection) {
        guard clients.contains(where: { $0 === client }), client.deadline > .now else { return }
        client.approved = true
        objectWillChange.send()
    }

    func share(_ scene: NamedScene?, with client: MCPConnection) {
        if let scene, !validScene(scene) { return }
        client.scene = scene
        client.sceneRef = UUID()
        if let review = client.pending, case .adjustments(_, .some) = review.action { cancel(client, id: review.id) }
        objectWillChange.send()
    }

    func allowStill(_ client: MCPConnection) {
        if let source = previewSource, client.approved {
            client.still = (source, .now + .seconds(30))
        }
        objectWillChange.send()
    }

    private func validScene(_ scene: NamedScene) -> Bool {
        director.sceneLibrary.problem == nil && director.sceneLibrary.scenes.contains(scene)
    }

    private func active(_ client: MCPConnection) -> Bool {
        modeAllowed && client.approved && clients.contains { $0 === client }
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
            var code: String
            repeat { code = String(Int.random(in: 100000...999999)) } while clients.contains { $0.code == code }
            client = MCPConnection(id, label: label, code: code)
            clients.append(client)
        }
        client.recent.removeAll { $0 + .seconds(1) < now }
        guard client.recent.count < 12 else { return .failure("busy", "Slow down and retry later.") }
        client.recent.append(now)
        if client.lastRequest != tool {
            client.lastRequest = tool
            objectWillChange.send()
        }
        guard client.approved else {
            return .failure("approval_required", "Match code \(client.code) in FX3 Director → Studio → External assistants (MCP). Choose Allow status, then retry.")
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
            case "propose_adjustments", "propose_scene", "stage_prompter_draft":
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

    private var canChange: Bool {
        !applying && !director.editsLocked && director.busy == nil && director.takeSince == nil &&
        !director.lighting.manualEditInProgress
    }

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
                              "adjustmentsLocked": !canChange || client.snapshot?.readings.changesLocked != false, "reviewRequired": true, "statsAllowed": client.stats,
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
            guard client.stats else { return .failure("permission_denied", "Allow exposure readings for this connection in External assistants.") }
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
                               "message": "Review this request in FX3 Director → Studio → External assistants (MCP)."]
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
        objectWillChange.send()
    }

    /// Only a button on the Mac can reach this function. The button captures
    /// the exact review ID so a late click cannot approve its replacement.
    func accept(_ client: MCPConnection, id: String) async {
        guard active(client), let review = client.pending, review.id == id else { return }
        guard review.expires > .now else { cancel(client, id: id, status: "expired"); return }
        guard canChange else { lastOutcome = "Finish the current action or take before applying."; return }
        client.pending = nil
        applying = true
        defer { applying = false; objectWillChange.send() }
        client.outcomes[id] = ["id": id, "status": "applying", "mode": mode]
        lastOutcome = "Applying the reviewed request…"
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
        }
        outcome["id"] = id
        outcome["mode"] = mode
        client.outcomes[id] = outcome
        switch outcome["status"] as? String {
        case "applied": lastOutcome = "Applied the reviewed changes."
        case "partial", "outcome_unknown": lastOutcome = "Some changes could not be confirmed. Check the equipment before continuing."
        case "stale_snapshot": lastOutcome = "The setup or draft changed. Request a new review."
        default: lastOutcome = "Couldn’t complete the request. Check current readings and permissions."
        }
    }
}
