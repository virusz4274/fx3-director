import Darwin
import Foundation
import StudioCore
import Testing
@testable import FX3Director
@testable import StudioBridge
@testable import StudioMCP

private typealias WorkflowJSON = [String: Any]

private enum ProtocolFixtureError: Error {
    case closed, timeout, malformedReply
}

/// MCPServer writes complete newline-terminated frames from either its caller
/// or its worker. The test consumes them asynchronously without blocking the
/// main actor, which also runs the simulated workspace.
private final class ProtocolMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [Data] = []

    func append(_ frame: Data) { lock.withLock { frames.append(frame) } }
    func next() -> Data? {
        lock.withLock { frames.isEmpty ? nil : frames.removeFirst() }
    }
}

private final class ProtocolReply: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    func set(_ data: Data) { lock.withLock { self.data = data } }
    func get() -> Data? { lock.withLock { data } }
}

private protocol ProtocolTransport: AnyObject, Sendable {
    var id: UUID { get }
    func request(_ bytes: Data) throws -> Data
    func close()
    @MainActor func waitUntilIdle() async throws
}

/// A test-only, in-process connection. It does not create a listener, connect
/// to a pathname, spawn a helper, or use the ordinary studio endpoint. The
/// real helper's worker calls this closure, which forwards bytes to the real
/// main-actor workspace. Closing schedules the same workspace removal that a
/// real socket disconnect would cause; it does not claim to test socket health.
private final class ProtocolMemoryTransport: ProtocolTransport, @unchecked Sendable {
    let id = UUID()
    private let workspace: MCPWorkspace
    private let lock = NSLock()
    private var open = true
    private var active = 0

    init(workspace: MCPWorkspace) { self.workspace = workspace }

    private var isOpen: Bool { lock.withLock { open } }
    private var isIdle: Bool { lock.withLock { active == 0 } }

    private func begin() -> Bool {
        lock.withLock {
            guard open else { return false }
            active += 1
            return true
        }
    }

    private func finish() { lock.withLock { active -= 1 } }

    func request(_ bytes: Data) throws -> Data {
        guard begin() else { throw ProtocolFixtureError.closed }
        let result = ProtocolReply()
        let completed = DispatchSemaphore(value: 0)
        let task = Task { @MainActor [self] in
            defer { finish(); completed.signal() }
            guard isOpen, !Task.isCancelled else { return }
            let response = await workspace.receive(id, data: bytes)
            guard isOpen, !Task.isCancelled else { return }
            result.set(response)
        }
        guard completed.wait(timeout: .now() + 5) == .success else {
            task.cancel()
            throw ProtocolFixtureError.timeout
        }
        guard let response = result.get() else { throw ProtocolFixtureError.closed }
        return response
    }

    func close() {
        let shouldRemove = lock.withLock {
            guard open else { return false }
            open = false
            active += 1
            return true
        }
        guard shouldRemove else { return }
        Task { @MainActor [self] in
            defer { finish() }
            if let client = workspace.clients.first(where: { $0.id == id }) {
                workspace.disconnect(client)
            }
        }
    }

    @MainActor func waitUntilIdle() async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !isIdle && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard isIdle else { throw ProtocolFixtureError.timeout }
    }
}

#if DEBUG
/// Owns anonymous server peers and connects the workspace's test-only health
/// override to each real Peer probe. No listener or filesystem path is used.
@MainActor private final class ProtocolSocketPeers {
    private var peers: [UUID: Peer] = [:]
    private(set) var dropped: [UUID] = []
    private(set) var dispatched: [UUID: Int] = [:]
    private(set) var probes: [UUID] = []
    var beforeProbe: (@MainActor (UUID) -> Void)?
    var afterProbe: (@MainActor (UUID, Bool) -> Void)?

    func healthy(_ id: UUID) -> Bool { peers[id]?.isHealthy == true }

    func probe(_ id: UUID) -> Bool {
        probes.append(id)
        beforeProbe?(id)
        let result = healthy(id)
        afterProbe?(id, result)
        return result
    }

    func start(_ id: UUID, stream: Socket, executable: URL, workspace: MCPWorkspace) {
        let peer = Peer(stream) { [weak self, weak workspace] in
            guard let self, let peer = self.peers.removeValue(forKey: id) else { return }
            peer.stop()
            self.dropped.append(id)
            if let workspace, let client = workspace.clients.first(where: { $0.id == id }) {
                workspace.disconnect(client)
            }
        }
        peers[id] = peer
        peer.start(endpoint: StudioEndpoint(directory: "", expectedExecutable: executable)) { [weak self, weak workspace] data in
            guard let self, let workspace else { return MCPWorkspace.unavailable.encoded() }
            self.dispatched[id, default: 0] += 1
            return await workspace.receive(id, data: data)
        }
    }

    func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard condition() else { throw ProtocolFixtureError.timeout }
    }

    func stop() {
        beforeProbe = nil
        afterProbe = nil
        for peer in peers.values { peer.stop() }
        peers.removeAll()
    }
}

/// The real helper request path over a connected anonymous pair. The client
/// seam authenticates the peer and refuses pathname fallback; the server peer
/// verifies the same signed test process before dispatching to the workspace.
private final class ProtocolSocketTransport: ProtocolTransport, @unchecked Sendable {
    let id: UUID
    private let client: StudioSocketClient
    private let lock = NSLock()
    private var closed = false
    private var active = 0

    @MainActor init(workspace: MCPWorkspace, peers: ProtocolSocketPeers,
                    serverExpectedExecutable: URL? = nil) throws {
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
            throw StudioSocketError.unavailable
        }
        defer {
            for descriptor in descriptors where descriptor >= 0 { Darwin.close(descriptor) }
        }
        let serverStream = try Socket(descriptors[0])
        descriptors[0] = -1
        let clientStream = try Socket(descriptors[1])
        descriptors[1] = -1
        let executable = try #require(Bundle.main.executableURL?.resolvingSymlinksInPath())
        id = UUID()
        client = try StudioSocketClient(anonymousStream: clientStream, expectedExecutable: executable)
        peers.start(id, stream: serverStream, executable: serverExpectedExecutable ?? executable, workspace: workspace)
    }

    func request(_ bytes: Data) throws -> Data {
        let started = lock.withLock {
            guard !closed else { return false }
            active += 1
            return true
        }
        guard started else { throw ProtocolFixtureError.closed }
        defer { lock.withLock { active -= 1 } }
        return try client.request(bytes)
    }

    func close() {
        let shouldClose = lock.withLock {
            guard !closed else { return false }
            closed = true
            return true
        }
        if shouldClose { client.close() }
    }

    @MainActor func waitUntilIdle() async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while lock.withLock({ active != 0 }) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard lock.withLock({ active == 0 }) else { throw ProtocolFixtureError.timeout }
    }
}
#endif

/// Feed the real stdin parser in fragments, then read the real JSON-RPC
/// responses. The bridge is either in memory or a connected anonymous pair.
@MainActor private final class ProtocolClient {
    private var input = MCPInput()
    private var nextID = 0
    private let mailbox: ProtocolMailbox
    private let transport: any ProtocolTransport
    private let server: MCPServer
    private var stopped = false

    init(transport: any ProtocolTransport, demo: Bool = true) {
        let mailbox = ProtocolMailbox()
        self.mailbox = mailbox
        self.transport = transport
        server = MCPServer(label: "codex", demo: demo, request: { try transport.request($0) },
                           disconnect: { transport.close() }, output: { mailbox.append($0) })
    }

    var connectionID: UUID { transport.id }

    private func send(_ message: WorkflowJSON) throws {
        guard !stopped else { throw ProtocolFixtureError.closed }
        let bytes = try JSONSerialization.data(withJSONObject: message, options: .withoutEscapingSlashes) + Data([10])
        let first = min(1, bytes.count), second = max(first, bytes.count / 2)
        let chunks = [Data(bytes.prefix(first)), Data(bytes.dropFirst(first).prefix(second - first)),
                      Data(bytes.dropFirst(second))]
        let server = self.server
        for chunk in chunks { input.feed(chunk, receive: server.receive) }
    }

    func notify(_ method: String, params: WorkflowJSON = [:]) throws {
        try send(["jsonrpc": "2.0", "method": method, "params": params])
    }

    func call(_ method: String, params: WorkflowJSON = [:]) async throws -> WorkflowJSON {
        nextID += 1
        let id = nextID
        try send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let bytes = mailbox.next() {
                guard bytes.last == 10, !bytes.dropLast().contains(10),
                      let response = try JSONSerialization.jsonObject(with: bytes) as? WorkflowJSON,
                      response["id"] as? Int == id else { throw ProtocolFixtureError.malformedReply }
                return response
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw ProtocolFixtureError.timeout
    }

    func result(_ method: String, params: WorkflowJSON = [:]) async throws -> WorkflowJSON {
        let response = try await call(method, params: params)
        #expect(response["error"] == nil)
        return try #require(response["result"] as? WorkflowJSON)
    }

    func tool(_ name: String, _ arguments: WorkflowJSON = [:], modern: Bool = false) async throws
        -> (value: WorkflowJSON, failed: Bool) {
        var params: WorkflowJSON = ["name": name, "arguments": arguments]
        if modern { params["_meta"] = protocolMetadata }
        let body = try await result("tools/call", params: params)
        return (try #require(body["structuredContent"] as? WorkflowJSON),
                try #require(body["isError"] as? Bool))
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        server.stop()
    }

    func waitUntilIdle() async throws { try await transport.waitUntilIdle() }
}

private let protocolMetadata: WorkflowJSON = [
    "io.modelcontextprotocol/protocolVersion": "2026-07-28",
    "io.modelcontextprotocol/clientCapabilities": WorkflowJSON()
]

/// The only light is an in-memory fake; a successful write changes its value
/// and returns a fresh observation without opening Bluetooth, USB or a socket.
@MainActor private final class ProtocolLamp: LightSession {
    let device = DeviceID("private-protocol-fixture-\(UUID())")
    private(set) var reading = LightPatch(brightness: 60, colour: .white(5500))
    private(set) var writes = 0

    var endpoints: [LightEndpoint] {
        [.init(session: .init(device: device, generation: 1), name: "private-fixture-lamp",
               reading: reading, capabilities: .init(intensity: 1...100, kelvin: 2700...6500, kelvinStep: 100))]
    }

    func apply(_ change: LightPatch, to target: LightEndpoint,
               permitted: @escaping @MainActor () -> Bool) async throws -> LightReceipt {
        guard target == endpoints.first, permitted() else { throw CameraError("Synthetic light request blocked") }
        writes += 1
        reading.brightness = change.brightness ?? reading.brightness
        reading.colour = change.colour ?? reading.colour
        return .init(.confirmed, observed: endpoints.first, detail: "Synthetic confirmation")
    }

    func close() {}
}

@MainActor private final class ProtocolWorkflowFixture {
    let camera: Camera
    let director: Director
    let reader: PrompterSession
    let workspace: MCPWorkspace
    private var clients: [ProtocolClient] = []

    init(testPeerHealth: @escaping @MainActor (UUID) -> Bool = { _ in true }) {
        let frames = FrameStore()
        let camera = Camera(frames: frames, simulatedOnly: true)
        camera.wantsLiveView = false
        let director = Director(camera: camera, frames: frames)
        let speech = PrompterSpeech { _, _, _ in throw CameraError("Unexpected fixture microphone") }
        let web = PrompterWeb(address: { nil })
        let reader = PrompterSession(director: director, directory: nil, speech: speech, web: web)
        self.camera = camera
        self.director = director
        self.reader = reader
        // Direct tests have no peer; socket-pair tests inject the actual Peer
        // probe. Neither starts the production pathname listener.
        workspace = MCPWorkspace(director: director, reader: reader, testPeerHealth: testPeerHealth)
    }

    func client(transport: (any ProtocolTransport)? = nil) -> ProtocolClient {
        let client = ProtocolClient(transport: transport ?? ProtocolMemoryTransport(workspace: workspace))
        clients.append(client)
        return client
    }

    func connection(_ client: ProtocolClient) throws -> MCPConnection {
        try #require(workspace.clients.first { $0.id == client.connectionID })
    }

    func clean() async throws {
        for client in clients { client.stop() }
        var firstError: Error?
        for client in clients {
            do { try await client.waitUntilIdle() }
            catch { if firstError == nil { firstError = error } }
        }
        workspace.stop()
        reader.end(resumeDirector: false)
        let monitor = director.observationMonitor
        monitor?.cancel()
        await monitor?.value
        director.lighting.shutdown()
        await camera.finish()
        if let firstError { throw firstError }
    }
}

@MainActor private func withProtocolWorkflow(
    _ body: @MainActor (ProtocolWorkflowFixture) async throws -> Void
) async throws {
    let fixture = ProtocolWorkflowFixture()
    do {
        try await body(fixture)
        try await fixture.clean()
    } catch {
        try? await fixture.clean()
        throw error
    }
}

private func protocolPlan(_ request: String, title: String = "Three-shot rehearsal") -> WorkflowJSON {
    ["requestId": request, "title": title, "look": "Soft daylight", "shots": [
        ["title": "Opening", "line": "Welcome", "framing": "Close", "light": "Soft key", "seconds": 3],
        ["title": "Detail", "line": "Details here", "framing": "Medium", "light": "Window", "seconds": 4],
        ["title": "Cutaway", "line": "", "framing": "Hands", "light": "Window", "seconds": 3]
    ] as [WorkflowJSON]]
}

#if DEBUG
@MainActor private func withSocketProtocolWorkflow(
    _ body: @MainActor (ProtocolWorkflowFixture, ProtocolSocketPeers) async throws -> Void
) async throws {
    let peers = ProtocolSocketPeers()
    let fixture = ProtocolWorkflowFixture(testPeerHealth: { [weak peers] id in peers?.probe(id) == true })
    defer { peers.stop() }
    do {
        try await body(fixture, peers)
        try await fixture.clean()
    } catch {
        try? await fixture.clean()
        throw error
    }
}

/// A non-USB adapter that fails if a test unexpectedly tries to open a camera.
@MainActor private final class ProtocolArchiveCamera: TetherCamera {
    private(set) var calls: [String] = []
    func open() async throws { calls.append("open"); throw CameraError("Unexpected fixture camera open") }
    func readings() async throws -> [CameraReadout] { calls.append("readings"); return [] }
    func close() async throws { calls.append("close") }
}

@MainActor private final class ProtocolArchiveEquipment {
    let camera = ProtocolArchiveCamera()
    private(set) var cameraFactories = 0, phoneChannels = 0
    private(set) var obsRequests: [String] = []

    func makeCamera() -> any TetherCamera { cameraFactories += 1; return camera }
    func makePhoneChannel() -> (any BlackmagicChannel)? { phoneChannels += 1; return nil }
    func requestOBS(_ name: String, _ data: [String: Any]) async throws -> [String: Any] {
        obsRequests.append(name)
        throw CameraError("Unexpected fixture OBS request")
    }
}

private enum ProtocolArchiveFault: LocalizedError {
    case injected
    var errorDescription: String? { "private-fixture-diagnostic" }
}

/// Hold the known synthetic archive inode to model an uncoordinated editor.
/// The descriptor never follows a symlink or writes to an unexpected file.
private final class ProtocolArchiveExternalEditor {
    private let handle: FileHandle

    init(file: URL, expected: Data) throws {
        let fd = file.path.withCString { Darwin.open($0, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard fd >= 0 else { throw CameraError("Could not open the synthetic archive.") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              info.st_uid == geteuid(), info.st_nlink == 1,
              let observed = try handle.readToEnd(), observed == expected else {
            throw CameraError("The synthetic archive changed before the fixture edit.")
        }
        self.handle = handle
    }

    func replaceContents(with bytes: Data) throws {
        try handle.seek(toOffset: 0)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: bytes)
    }

    func close() throws { try handle.close() }
}

/// A real archive save with private synthetic files and preferences. Camera
/// discovery, recorder commands, phone channels, OBS and AI are not started.
/// The archive mode is live only so Director takes its persistent save path.
@MainActor private final class ProtocolArchiveWorkflowFixture {
    let directory: URL
    let suite: String
    let defaults: UserDefaults
    let equipment: ProtocolArchiveEquipment
    let model: TetherModel
    let camera: Camera
    let director: Director
    let reader: PrompterSession
    let peers: ProtocolSocketPeers
    let workspace: MCPWorkspace
    private var clients: [ProtocolClient] = []
    private var reopened: [Director] = []
    let sentinelBytes = Data("Synthetic fixture, not a recording.".utf8)

    var archive: URL { directory.appendingPathComponent("script.json") }
    var sentinel: URL { directory.appendingPathComponent("synthetic-preserve.bin") }

    init() throws {
        let parent = TestScratch.parent.resolvingSymlinksInPath().standardizedFileURL
        let directory = parent.appendingPathComponent("SocketMCPArchive-\(UUID().uuidString)", isDirectory: true)
        guard directory.deletingLastPathComponent().path == parent.path,
              directory.path.withCString({ Darwin.mkdir($0, mode_t(0o700)) }) == 0 else {
            throw CameraError("Could not create an isolated archive fixture.")
        }
        var info = stat()
        guard directory.path.withCString({ lstat($0, &info) }) == 0,
              TestScratch.isPrivateDirectory(info), directory.resolvingSymlinksInPath().path == directory.path else {
            throw CameraError("The archive fixture is not a private canonical directory.")
        }
        let suite = "SocketMCPArchive.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let equipment = ProtocolArchiveEquipment()
        let model = TetherModel(name: "Inert fixture camera", setup: "", make: { equipment.makeCamera() })
        let frames = FrameStore()
        let phones = BlackmagicPhones(defaults: defaults, makeChannel: { equipment.makePhoneChannel() })
        let camera = Camera(frames: frames, phones: phones)
        camera.wantsLiveView = false
        let obs = OBS(transport: { name, data in try await equipment.requestOBS(name, data) })
        let advisor = StudioAdvisor(registry: .init(providers: []), defaults: defaults)
        let director = Director(camera: camera, frames: frames, advisor: advisor, obs: obs,
                                defaults: defaults, directory: directory)
        director.speak = false
        let speech = PrompterSpeech { _, _, _ in throw CameraError("Unexpected fixture microphone") }
        let web = PrompterWeb(address: { nil })
        let reader = PrompterSession(director: director, directory: nil, speech: speech, web: web)
        let peers = ProtocolSocketPeers()
        self.directory = directory
        self.suite = suite
        self.defaults = defaults
        self.equipment = equipment
        self.model = model
        self.camera = camera
        self.director = director
        self.reader = reader
        self.peers = peers
        self.workspace = MCPWorkspace(director: director, reader: reader, preferences: defaults,
                                      testPeerHealth: { [weak peers] id in peers?.probe(id) == true })
        try sentinelBytes.write(to: sentinel, options: .withoutOverwriting)
    }

    func prepare() async throws {
        let source = CameraSource(id: "socket.archive.fixture", name: model.name, model: model)
        await camera.select(source, connect: false)
        camera.wantsLiveView = false
        try #require(camera.source == source && camera.tether.phase == .idle && !model.usesUSB)
        try #require(director.persists && !camera.simulatedOnly && !camera.demo && !workspace.demo)
        try #require(director.advisor.registry.providers.isEmpty && !workspace.running)
    }

    func seed() throws -> (Script, Data) {
        var shot = Shot(title: "Original", line: "Keep this", framing: "", light: "", seconds: 3)
        shot.good = true
        shot.takes = 2
        var original = Script(title: "Original plan", look: "Original look", shots: [shot])
        original.selectedShotID = shot.id
        director.script = original
        try #require(director.scriptProblem == nil && !director.scriptUnreadable)
        let bytes = try Data(contentsOf: archive)
        try #require(try JSONDecoder().decode(Script.self, from: bytes) == original)
        reader.draft = "Separate reader draft"
        return (original, bytes)
    }

    func client() throws -> (ProtocolClient, ProtocolSocketTransport) {
        let transport = try ProtocolSocketTransport(workspace: workspace, peers: peers)
        let client = ProtocolClient(transport: transport, demo: false)
        clients.append(client)
        return (client, transport)
    }

    func reopen() -> Director {
        let frames = FrameStore()
        let phones = BlackmagicPhones(defaults: defaults, makeChannel: { nil })
        let camera = Camera(frames: frames, phones: phones)
        camera.wantsLiveView = false
        let advisor = StudioAdvisor(registry: .init(providers: []), defaults: defaults)
        let obs = OBS(transport: { _, _ in throw CameraError("Unexpected reopened OBS request") })
        let result = Director(camera: camera, frames: frames, advisor: advisor, obs: obs,
                              defaults: defaults, directory: directory)
        reopened.append(result)
        return result
    }

    func candidates() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix(".") && $0.hasSuffix(".tmp") }
    }

    func clean() async throws {
        for client in clients { client.stop() }
        var firstError: Error?
        for client in clients {
            do { try await client.waitUntilIdle() }
            catch { if firstError == nil { firstError = error } }
        }
        workspace.stop()
        reader.end(resumeDirector: false)
        peers.stop()
        director.scriptCompareAndSaveTestHook = nil
        for item in [director] + reopened {
            let monitor = item.observationMonitor
            monitor?.cancel()
            await monitor?.value
            await item.historyStore.waitForWrites()
            item.lighting.shutdown()
            await item.camera.finish()
        }
        defaults.removePersistentDomain(forName: suite)
        #expect(equipment.cameraFactories == 0 && equipment.camera.calls.isEmpty)
        #expect(equipment.phoneChannels == 0 && equipment.obsRequests.isEmpty)
        // Keep these tiny synthetic files in the test temp parent. Avoid
        // recursively deleting a folder whose entries may have changed.
        if let firstError { throw firstError }
    }
}

@MainActor private func withSocketArchiveWorkflow(
    _ body: @MainActor (ProtocolArchiveWorkflowFixture) async throws -> Void
) async throws {
    let fixture = try ProtocolArchiveWorkflowFixture()
    do {
        try await fixture.prepare()
        try await body(fixture)
        try await fixture.clean()
    } catch {
        try? await fixture.clean()
        throw error
    }
}

@MainActor private func socketArchiveProposal(
    _ fixture: ProtocolArchiveWorkflowFixture, request: String
) async throws -> (ProtocolClient, ProtocolSocketTransport, MCPConnection, String) {
    let (client, transport) = try fixture.client()
    let peerID = client.connectionID
    try await fixture.peers.waitUntil { fixture.peers.healthy(peerID) }
    _ = try await client.result("initialize", params: ["protocolVersion": "2025-11-25"])
    let proposal = try await client.tool("stage_shot_plan", protocolPlan(request))
    try #require(!proposal.failed && proposal.value["status"] as? String == "pending_review")
    let reviewID = try #require(proposal.value["id"] as? String)
    let connection = try #require(fixture.workspace.clients.first { $0.id == peerID })
    try #require(connection.pending?.id == reviewID)
    return (client, transport, connection, reviewID)
}

@Test @MainActor func socketMCPArchiveHealthyReviewPersistsAndReopens() async throws {
    try await withSocketArchiveWorkflow { f in
        let (original, before) = try f.seed()
        let (client, _, connection, reviewID) = try await socketArchiveProposal(f, request: "archive-healthy")
        let id = client.connectionID
        let staged = try Data(contentsOf: f.archive)
        #expect(f.director.script == original && staged == before)
        var candidateSeen = false, healthyAtProbe = false
        var diskAtProbe: Data?
        f.peers.beforeProbe = { peer in
            guard peer == id else { return }
            candidateSeen = (try? f.candidates().count) == 1
            diskAtProbe = try? Data(contentsOf: f.archive)
            healthyAtProbe = f.peers.healthy(peer)
        }
        await f.workspace.accept(connection, id: reviewID)
        let outcome = try await client.tool("get_operation_status", ["id": reviewID])
        let saved = try #require(f.director.script)
        let after = try Data(contentsOf: f.archive)
        let decoded = try JSONDecoder().decode(Script.self, from: after)
        let sentinel = try Data(contentsOf: f.sentinel)
        let remainingCandidates = try f.candidates()
        #expect(candidateSeen && healthyAtProbe && diskAtProbe == before && f.peers.probes == [id])
        #expect(!outcome.failed && outcome.value["status"] as? String == "applied")
        #expect(after != before && decoded == saved)
        #expect(saved.shots.map(\.title) == ["Opening", "Detail", "Cutaway"] && saved.shots[2].line.isEmpty)
        #expect(saved.shots.allSatisfy { $0.id != original.shots[0].id && !$0.good && $0.takes == 0 })
        #expect(remainingCandidates.isEmpty && sentinel == f.sentinelBytes)
        let reopened = f.reopen()
        #expect(reopened.script == saved && reopened.shot?.id == saved.shots[0].id)
        #expect(f.reader.draft == "Separate reader draft" && !f.reader.active && !f.director.isRecording)
        client.stop()
        try await f.peers.waitUntil { f.peers.dropped.contains(id) }
        #expect((try Data(contentsOf: f.archive)) == after && f.workspace.clients.isEmpty)
    }
}

@Test @MainActor func socketMCPArchiveCloseBeforeProbePreservesOriginal() async throws {
    try await withSocketArchiveWorkflow { f in
        let (original, before) = try f.seed()
        let revision = f.director.scriptRevision
        let (client, transport, connection, reviewID) = try await socketArchiveProposal(f, request: "archive-close-before")
        let id = client.connectionID
        var candidateSeen = false, healthyBeforeClose = false, closedBeforeCallback = false
        var diskAtProbe: Data?
        f.peers.beforeProbe = { peer in
            guard peer == id else { return }
            candidateSeen = (try? f.candidates().count) == 1
            diskAtProbe = try? Data(contentsOf: f.archive)
            healthyBeforeClose = f.peers.healthy(peer)
            transport.close()
            closedBeforeCallback = !f.peers.healthy(peer) && !f.peers.dropped.contains(peer)
        }
        await f.workspace.accept(connection, id: reviewID)
        #expect(candidateSeen && diskAtProbe == before && healthyBeforeClose && closedBeforeCallback)
        #expect(f.peers.probes == [id] && connection.pending == nil)
        #expect(connection.outcomes[reviewID]?["status"] as? String == "failed")
        #expect(connection.outcomes[reviewID]?["reason"] as? String == "connection_unverified")
        #expect(f.director.script == original && f.director.scriptRevision == revision)
        let after = try Data(contentsOf: f.archive)
        let sentinel = try Data(contentsOf: f.sentinel)
        let remainingCandidates = try f.candidates()
        #expect(after == before && remainingCandidates.isEmpty)
        #expect(sentinel == f.sentinelBytes && f.reader.draft == "Separate reader draft")
        try await f.peers.waitUntil { f.peers.dropped.contains(id) }
        #expect(f.workspace.clients.isEmpty && f.workspace.reviewOutcomes.last?.status == "connection_unverified")
        let reopened = f.reopen()
        #expect(reopened.script == original && !f.director.isRecording)
    }
}

@Test @MainActor func socketMCPArchiveCloseAfterProbeCannotUndoCommit() async throws {
    try await withSocketArchiveWorkflow { f in
        let (original, before) = try f.seed()
        let (client, transport, connection, reviewID) = try await socketArchiveProposal(f, request: "archive-close-after")
        let id = client.connectionID
        var candidateSeen = false, closedAfterHealthyProbe = false
        var diskAtProbe: Data?
        f.peers.beforeProbe = { peer in
            guard peer == id else { return }
            candidateSeen = (try? f.candidates().count) == 1
            diskAtProbe = try? Data(contentsOf: f.archive)
        }
        f.peers.afterProbe = { peer, healthy in
            guard peer == id, healthy else { return }
            transport.close()
            closedAfterHealthyProbe = !f.peers.healthy(peer) && !f.peers.dropped.contains(peer)
        }
        await f.workspace.accept(connection, id: reviewID)
        let saved = try #require(f.director.script)
        let after = try Data(contentsOf: f.archive)
        let decoded = try JSONDecoder().decode(Script.self, from: after)
        let sentinel = try Data(contentsOf: f.sentinel)
        let remainingCandidates = try f.candidates()
        #expect(candidateSeen && diskAtProbe == before && closedAfterHealthyProbe && f.peers.probes == [id])
        #expect(connection.outcomes[reviewID]?["status"] as? String == "applied")
        #expect(saved != original && after != before && decoded == saved)
        #expect(remainingCandidates.isEmpty && sentinel == f.sentinelBytes)
        try await f.peers.waitUntil { f.peers.dropped.contains(id) }
        let afterDisconnect = try Data(contentsOf: f.archive)
        #expect(f.workspace.clients.isEmpty && afterDisconnect == after)
        #expect(f.reopen().script == saved && f.reader.draft == "Separate reader draft" && !f.director.isRecording)
    }
}

@Test @MainActor func socketMCPArchiveLateExternalEditIsRejected() async throws {
    try await withSocketArchiveWorkflow { f in
        let (original, before) = try f.seed()
        let revision = f.director.scriptRevision
        let request = "archive-late-conflict"
        let (client, _, connection, reviewID) = try await socketArchiveProposal(f, request: request)
        let id = client.connectionID
        let editor = try ProtocolArchiveExternalEditor(file: f.archive, expected: before)
        var external = original
        external.title = "Synthetic external version"
        let externalBytes = try JSONEncoder().encode(external)
        var candidateSeen = false, edited = false, healthy = false
        var editError: Error?
        f.peers.beforeProbe = { peer in
            guard peer == id else { return }
            candidateSeen = (try? f.candidates().count) == 1
            do { try editor.replaceContents(with: externalBytes); edited = true }
            catch { editError = error }
        }
        f.peers.afterProbe = { peer, result in if peer == id { healthy = result } }
        await f.workspace.accept(connection, id: reviewID)
        f.peers.beforeProbe = nil
        f.peers.afterProbe = nil
        try editor.close()
        try #require(editError == nil && edited && candidateSeen && healthy && f.peers.probes == [id])

        let outcome = try await client.tool("get_operation_status", ["id": reviewID])
        let after = try Data(contentsOf: f.archive)
        let sentinel = try Data(contentsOf: f.sentinel)
        let remainingCandidates = try f.candidates()
        #expect(!outcome.failed && outcome.value["status"] as? String == "stale_snapshot")
        #expect(f.director.script == original && f.director.scriptRevision == revision && f.director.scriptUnreadable)
        #expect(after == externalBytes && after != before && remainingCandidates.isEmpty)
        #expect(sentinel == f.sentinelBytes && f.reader.draft == "Separate reader draft")
        #expect(f.reopen().script == external && !f.director.isRecording)

        // Repeating the same request returns its prior outcome, while a new
        // proposal cannot ask for approval against an unreadable baseline.
        let repeated = try await client.tool("stage_shot_plan", protocolPlan(request))
        let refused = try await client.tool("stage_shot_plan", protocolPlan("archive-conflict-retry"))
        #expect(!repeated.failed && repeated.value["id"] as? String == reviewID)
        #expect(repeated.value["status"] as? String == "stale_snapshot")
        #expect(refused.failed && refused.value["code"] as? String == "archive_unavailable")
        let afterRefusal = try Data(contentsOf: f.archive)
        #expect(connection.pending == nil && afterRefusal == externalBytes)
        let wire = String(decoding: try JSONSerialization.data(withJSONObject: refused.value), as: UTF8.self)
        #expect(!wire.contains(f.directory.path) && !wire.contains(external.title))
    }
}

@Test @MainActor func socketMCPArchivePreInstallFailureCanRetry() async throws {
    try await withSocketArchiveWorkflow { f in
        let (original, before) = try f.seed()
        let revision = f.director.scriptRevision
        let request = "archive-failed-before-install"
        let (client, _, connection, reviewID) = try await socketArchiveProposal(f, request: request)
        let id = client.connectionID
        var stages: [StudioStorage.ArchiveFile.WriteStage] = []
        f.director.scriptCompareAndSaveTestHook = { stage in
            stages.append(stage)
            if stage == .willInstall { throw ProtocolArchiveFault.injected }
        }
        await f.workspace.accept(connection, id: reviewID)
        let failed = try await client.tool("get_operation_status", ["id": reviewID])
        let afterFailure = try Data(contentsOf: f.archive)
        let candidates = try f.candidates()
        #expect(stages == [.openedCandidate, .willWriteCandidate, .willInstall] && f.peers.probes == [id])
        #expect(!failed.failed && failed.value["status"] as? String == "failed")
        #expect(Set(failed.value.keys) == Set(["id", "mode", "status"]))
        #expect(f.director.script == original && f.director.scriptRevision == revision && !f.director.scriptUnreadable)
        #expect(afterFailure == before && candidates.isEmpty)
        #expect(!String(describing: failed.value).contains("private-fixture-diagnostic"))

        let repeated = try await client.tool("stage_shot_plan", protocolPlan(request))
        #expect(!repeated.failed && repeated.value["id"] as? String == reviewID && repeated.value["status"] as? String == "failed")
        #expect(stages.count == 3 && connection.pending == nil)
        f.director.scriptCompareAndSaveTestHook = nil
        let pending = try await client.tool("stage_shot_plan", protocolPlan("archive-safe-retry"))
        let retryID = try #require(pending.value["id"] as? String)
        #expect(!pending.failed && pending.value["status"] as? String == "pending_review")
        #expect((try Data(contentsOf: f.archive)) == before)
        await f.workspace.accept(connection, id: retryID)
        let retried = try await client.tool("get_operation_status", ["id": retryID])
        let saved = try #require(f.director.script)
        let afterRetry = try Data(contentsOf: f.archive)
        let sentinel = try Data(contentsOf: f.sentinel)
        let remainingCandidates = try f.candidates()
        #expect(!retried.failed && retried.value["status"] as? String == "applied" && f.peers.probes == [id, id])
        #expect(saved != original && afterRetry != before && f.reopen().script == saved)
        #expect(sentinel == f.sentinelBytes && remainingCandidates.isEmpty && !f.director.isRecording)
    }
}

@Test @MainActor func socketMCPArchiveUnverifiedSaveIsQuarantined() async throws {
    let faultStages: [StudioStorage.ArchiveFile.WriteStage] = [.didInstall, .didCoordinate]
    for (index, faultStage) in faultStages.enumerated() {
        try await withSocketArchiveWorkflow { f in
            let (original, before) = try f.seed()
            let revision = f.director.scriptRevision
            let request = "archive-unverified-\(index)"
            let (client, _, connection, reviewID) = try await socketArchiveProposal(f, request: request)
            let id = client.connectionID
            var stages: [StudioStorage.ArchiveFile.WriteStage] = []
            f.director.scriptCompareAndSaveTestHook = { stage in
                stages.append(stage)
                if stage == faultStage { throw ProtocolArchiveFault.injected }
            }
            await f.workspace.accept(connection, id: reviewID)
            let expectedStages: [StudioStorage.ArchiveFile.WriteStage] =
                [.openedCandidate, .willWriteCandidate, .willInstall, .didInstall] +
                (faultStage == .didCoordinate ? [.didCoordinate] : [])
            let outcome = try await client.tool("get_operation_status", ["id": reviewID])
            let after = try Data(contentsOf: f.archive)
            let installed = try JSONDecoder().decode(Script.self, from: after)
            let sentinel = try Data(contentsOf: f.sentinel)
            let candidates = try f.candidates()
            #expect(stages == expectedStages && f.peers.probes == [id])
            #expect(!outcome.failed && outcome.value["status"] as? String == "outcome_unknown")
            #expect(outcome.value["reason"] as? String == "archive_unverified")
            #expect(Set(outcome.value.keys) == Set(["id", "mode", "status", "reason"]))
            #expect(f.director.script == original && f.director.scriptRevision == revision && f.director.scriptUnreadable)
            #expect(f.director.scriptProblem?.contains("may have changed") == true)
            #expect(f.workspace.reviewOutcomes.last?.status == "archive_unverified")
            #expect(f.workspace.lastOutcome.contains("Reopen FX3 Director") && f.workspace.lastOutcome.contains("inspect"))
            #expect(after != before && installed.shots.map(\.title) == ["Opening", "Detail", "Cutaway"])
            #expect(sentinel == f.sentinelBytes && candidates.isEmpty && f.reader.draft == "Separate reader draft")
            let wire = String(decoding: try JSONSerialization.data(withJSONObject: outcome.value), as: UTF8.self)
            #expect(!wire.contains(f.directory.path) && !wire.contains("private-fixture-diagnostic"))
            #expect(!wire.contains("Three-shot rehearsal") && !wire.contains("Welcome"))

            // Same-ID retries return the uncertain result; a new ID cannot
            // create another review or touch the quarantined archive.
            let repeated = try await client.tool("stage_shot_plan", protocolPlan(request))
            let changed = try await client.tool("stage_shot_plan", protocolPlan(request, title: "Different request"))
            let refused = try await client.tool("stage_shot_plan", protocolPlan("archive-unverified-retry-\(index)"))
            #expect(!repeated.failed && repeated.value["id"] as? String == reviewID)
            #expect(repeated.value["status"] as? String == "outcome_unknown")
            #expect(changed.failed && changed.value["code"] as? String == "duplicate_request")
            #expect(refused.failed && refused.value["code"] as? String == "archive_unavailable")
            #expect(connection.pending == nil && stages == expectedStages && f.peers.probes == [id])
            #expect((try Data(contentsOf: f.archive)) == after)

            // The separate reader draft remains usable without touching the
            // quarantined plan, after its own explicit local approval.
            let draft = try await client.tool("stage_prompter_draft", ["requestId": "independent-draft-\(index)",
                                                                        "text": "Separate approved text"])
            let draftID = try #require(draft.value["id"] as? String)
            await f.workspace.accept(connection, id: draftID)
            let draftResult = try await client.tool("get_operation_status", ["id": draftID])
            let afterDraft = try Data(contentsOf: f.archive)
            #expect(!draftResult.failed && draftResult.value["status"] as? String == "applied")
            #expect(f.reader.draft == "Separate approved text" && afterDraft == after)
            #expect(stages == expectedStages && f.peers.probes == [id])
            let reopened = f.reopen()
            #expect(!reopened.scriptUnreadable && reopened.script == installed && !f.director.isRecording)
        }
    }
}

@Test @MainActor func socketMCPLegacyReviewedPlanAndDisconnectStayLocal() async throws {
    try await withSocketProtocolWorkflow { f, peers in
        let old = Script(title: "Existing", look: "Original", shots: [
            Shot(title: "Old", line: "Keep", framing: "", light: "", seconds: 3)
        ])
        f.director.script = old
        f.reader.draft = "Separate local draft"
        let transport = try ProtocolSocketTransport(workspace: f.workspace, peers: peers)
        let client = f.client(transport: transport), id = client.connectionID
        try await peers.waitUntil { peers.healthy(id) }
        #expect(f.workspace.demo && !f.workspace.running && !f.director.persists)

        let initialized = try await client.result("initialize", params: ["protocolVersion": "2025-11-25"])
        #expect(initialized["protocolVersion"] as? String == "2025-11-25")
        let listing = try await client.result("tools/list")
        #expect((listing["tools"] as? [WorkflowJSON])?.contains { $0["name"] as? String == "stage_shot_plan" } == true)
        let status = try await client.tool("get_studio_status")
        #expect(!status.failed && status.value["mode"] as? String == "simulated")

        let cancelled = try await client.tool("stage_shot_plan", protocolPlan("socket-cancel"))
        let cancelledID = try #require(cancelled.value["id"] as? String)
        let connection = try f.connection(client)
        #expect(cancelled.value["status"] as? String == "pending_review" && f.director.script == old)
        f.workspace.cancel(connection, id: cancelledID)
        let cancelledStatus = try await client.tool("get_operation_status", ["id": cancelledID])
        #expect(cancelledStatus.value["status"] as? String == "cancelled" && f.director.script == old)

        let proposed = try await client.tool("stage_shot_plan", protocolPlan("socket-retry"))
        let approvedID = try #require(proposed.value["id"] as? String)
        #expect(proposed.value["status"] as? String == "pending_review" && peers.healthy(id))
        await f.workspace.accept(connection, id: approvedID)
        let applied = try await client.tool("get_operation_status", ["id": approvedID])
        let plan = try #require(f.director.script)
        #expect(!applied.failed && applied.value["status"] as? String == "applied")
        #expect(peers.probes == [id] && plan.shots.map(\.title) == ["Opening", "Detail", "Cutaway"])
        #expect(plan.shots[2].line.isEmpty && plan.shots.allSatisfy { !$0.good && $0.takes == 0 })
        #expect(f.reader.draft == "Separate local draft" && !f.reader.active && !f.director.isRecording)

        let pending = try await client.tool("stage_shot_plan", protocolPlan("socket-disconnect", title: "Do not load"))
        let pendingID = try #require(pending.value["id"] as? String)
        #expect(peers.dispatched[id] == 6 && connection.pending?.id == pendingID)
        client.stop()
        try await client.waitUntilIdle()
        try await peers.waitUntil { peers.dropped.contains(id) }
        #expect(f.workspace.clients.isEmpty && connection.outcomes[pendingID]?["status"] as? String == "cancelled")
        await f.workspace.accept(connection, id: pendingID)
        #expect(f.director.script == plan)
        try f.director.doneAndNext()
        #expect(f.director.script?.shots.map(\.good) == [true, false, false])
        #expect(f.director.shot?.id == plan.shots[1].id && !f.director.isRecording)

        // A fresh anonymous pair models a new session, not production pathname reconnect.
        let nextTransport = try ProtocolSocketTransport(workspace: f.workspace, peers: peers)
        let next = f.client(transport: nextTransport), nextID = next.connectionID
        try await peers.waitUntil { peers.healthy(nextID) }
        _ = try await next.result("initialize", params: ["protocolVersion": "2025-11-25"])
        let oldOperation = try await next.tool("get_operation_status", ["id": approvedID])
        #expect(oldOperation.failed && oldOperation.value["code"] as? String == "unknown_operation")
        #expect(peers.dispatched[nextID] == 1 && nextID != id)
    }
}

@Test @MainActor func socketMCPClosedPeerFailsTheFinalPlanProbeBeforeDisconnectCallback() async throws {
    try await withSocketProtocolWorkflow { f, peers in
        let old = Script(title: "Keep", look: "Original", shots: [
            Shot(title: "Old", line: "Keep this", framing: "", light: "", seconds: 3)
        ])
        f.director.script = old
        f.reader.draft = "Keep the reader draft"
        let revision = f.director.scriptRevision
        let transport = try ProtocolSocketTransport(workspace: f.workspace, peers: peers)
        let client = f.client(transport: transport), id = client.connectionID
        try await peers.waitUntil { peers.healthy(id) }
        _ = try await client.result("initialize", params: ["protocolVersion": "2025-11-25"])
        let proposal = try await client.tool("stage_shot_plan", protocolPlan("socket-close-before-review"))
        let proposalID = try #require(proposal.value["id"] as? String)
        let connection = try f.connection(client)
        #expect(proposal.value["status"] as? String == "pending_review" && peers.healthy(id))

        // Stay on the main actor: the kernel sees shutdown before the queued
        // Peer drop callback has a chance to remove the workspace connection.
        transport.close()
        #expect(!peers.healthy(id) && !peers.dropped.contains(id))
        #expect(f.workspace.clients.contains { $0 === connection } && connection.pending?.id == proposalID)
        await f.workspace.accept(connection, id: proposalID)
        #expect(peers.probes == [id])
        #expect(connection.outcomes[proposalID]?["status"] as? String == "failed")
        #expect(connection.outcomes[proposalID]?["reason"] as? String == "connection_unverified")
        #expect(f.director.script == old && f.director.scriptRevision == revision)
        #expect(f.reader.draft == "Keep the reader draft" && !f.director.isRecording)
        try await peers.waitUntil { peers.dropped.contains(id) }
        #expect(f.workspace.clients.isEmpty && f.workspace.reviewOutcomes.last?.status == "connection_unverified")
    }
}

@Test @MainActor func socketMCPWrongPeerNeverReachesTheWorkspace() async throws {
    try await withSocketProtocolWorkflow { f, peers in
        let old = Script(title: "Keep", look: "Original", shots: [
            Shot(title: "Old", line: "Keep this", framing: "", light: "", seconds: 3)
        ])
        f.director.script = old
        f.reader.draft = "Keep the reader draft"
        let transport = try ProtocolSocketTransport(workspace: f.workspace, peers: peers,
                                                    serverExpectedExecutable: URL(fileURLWithPath: "/usr/bin/true"))
        let client = f.client(transport: transport), id = client.connectionID
        try await peers.waitUntil { peers.dropped.contains(id) }
        _ = try await client.result("initialize", params: ["protocolVersion": "2025-11-25"])
        let proposal = try await client.tool("stage_shot_plan", protocolPlan("wrong-peer"))
        #expect(proposal.failed && proposal.value["code"] as? String == "studio_unavailable")
        #expect(peers.dispatched[id] == nil && f.workspace.clients.isEmpty && peers.probes.isEmpty)
        #expect(f.director.script == old && f.reader.draft == "Keep the reader draft")
        #expect(!f.workspace.needsAttention && !f.director.isRecording)
    }
}

@Test @MainActor func socketMCPModernFakeLightReviewAndReadback() async throws {
    try await withSocketProtocolWorkflow { f, peers in
        let lamp = ProtocolLamp()
        f.director.lighting.register(lamp)
        let endpoint = try #require(lamp.endpoints.first)
        f.director.lighting.bind("key", to: endpoint.id)
        let transport = try ProtocolSocketTransport(workspace: f.workspace, peers: peers)
        let client = f.client(transport: transport), id = client.connectionID
        try await peers.waitUntil { peers.healthy(id) }
        let discovery = try await client.result("server/discover")
        #expect((discovery["supportedVersions"] as? [String])?.first == "2026-07-28")
        let listing = try await client.result("tools/list", params: ["_meta": protocolMetadata])
        #expect((listing["tools"] as? [WorkflowJSON])?.count == 11)

        let status = try await client.tool("get_studio_status", modern: true)
        let snapshot = try #require(status.value["snapshotRef"] as? String)
        let lights = try await client.tool("get_lights", ["snapshotRef": snapshot], modern: true)
        let row = try #require((lights.value["lights"] as? [WorkflowJSON])?.first)
        let handle = try #require(row["handle"] as? String)
        #expect(row["brightness"] as? Int == 60 && lamp.writes == 0)
        let publicBytes = try JSONSerialization.data(withJSONObject: lights.value)
        #expect(!String(decoding: publicBytes, as: UTF8.self).contains("private-"))
        let proposal = try await client.tool("propose_adjustments", [
            "requestId": "socket-light", "snapshotRef": snapshot, "camera": [],
            "lights": [["handle": handle, "brightness": 40]]
        ], modern: true)
        let proposalID = try #require(proposal.value["id"] as? String)
        let connection = try f.connection(client)
        #expect(proposal.value["status"] as? String == "pending_review" && lamp.writes == 0)
        await f.workspace.accept(connection, id: proposalID)
        let outcome = try await client.tool("get_operation_status", ["id": proposalID], modern: true)
        #expect(outcome.value["status"] as? String == "applied" && lamp.writes == 1)
        let refreshed = try await client.tool("get_studio_status", modern: true)
        let newSnapshot = try #require(refreshed.value["snapshotRef"] as? String)
        let readback = try await client.tool("get_lights", ["snapshotRef": newSnapshot], modern: true)
        let nextRow = try #require((readback.value["lights"] as? [WorkflowJSON])?.first)
        let newHandle = try #require(nextRow["handle"] as? String)
        #expect(newSnapshot != snapshot && nextRow["brightness"] as? Int == 40 && newHandle != handle)

        let pending = try await client.tool("propose_adjustments", [
            "requestId": "socket-revoke", "snapshotRef": newSnapshot, "camera": [],
            "lights": [["handle": newHandle, "brightness": 35]]
        ], modern: true)
        let pendingID = try #require(pending.value["id"] as? String)
        f.director.lighting.allowAI(false, for: endpoint.id)
        await f.workspace.accept(connection, id: pendingID)
        let revoked = try await client.tool("get_operation_status", ["id": pendingID], modern: true)
        #expect(revoked.value["status"] as? String == "stale_snapshot")
        #expect(lamp.writes == 1 && lamp.reading.brightness == 40 && !f.director.isRecording)
        #expect(peers.dispatched[id] == 8 && peers.probes.isEmpty)
    }
}
#endif

@Test @MainActor func inProcessMCPLegacyPlanReviewCancelRetryAndReconnect() async throws {
    try await withProtocolWorkflow { f in
        let old = Script(title: "Existing", look: "Original", shots: [
            Shot(title: "Old", line: "Keep", framing: "", light: "", seconds: 3)
        ])
        f.director.script = old
        f.reader.draft = "Separate local draft"
        let client = f.client()
        let initialized = try await client.result("initialize", params: ["protocolVersion": "2025-11-25"])
        #expect(initialized["protocolVersion"] as? String == "2025-11-25")
        try client.notify("notifications/initialized")
        let listing = try await client.result("tools/list")
        let tools = try #require(listing["tools"] as? [WorkflowJSON])
        #expect(tools.count == 11 && tools.contains { $0["name"] as? String == "stage_shot_plan" })
        let initial = try await client.tool("get_studio_status")
        let firstSnapshot = try #require(initial.value["snapshotRef"] as? String)
        #expect(!initial.failed && initial.value["mode"] as? String == "simulated")

        var invalid = protocolPlan("invalid")
        var injected = try #require(invalid["shots"] as? [WorkflowJSON])
        injected[0]["good"] = true
        invalid["shots"] = injected
        let refused = try await client.tool("stage_shot_plan", invalid)
        #expect(refused.failed && refused.value["code"] as? String == "invalid_arguments")
        #expect(f.director.script == old && f.reader.draft == "Separate local draft")

        let cancelled = try await client.tool("stage_shot_plan", protocolPlan("cancel"))
        let cancelledID = try #require(cancelled.value["id"] as? String)
        let connection = try f.connection(client)
        #expect(!cancelled.failed && cancelled.value["status"] as? String == "pending_review")
        #expect(f.director.script == old && connection.pending?.id == cancelledID)
        f.workspace.cancel(connection, id: cancelledID)
        let cancelledStatus = try await client.tool("get_operation_status", ["id": cancelledID])
        #expect(!cancelledStatus.failed && cancelledStatus.value["status"] as? String == "cancelled")

        let stale = try await client.tool("stage_shot_plan", protocolPlan("stale"))
        let staleID = try #require(stale.value["id"] as? String)
        f.director.script?.shots[0].title = "Changed locally"
        let changed = try #require(f.director.script)
        await f.workspace.accept(connection, id: staleID)
        let staleStatus = try await client.tool("get_operation_status", ["id": staleID])
        #expect(staleStatus.value["status"] as? String == "stale_snapshot" && f.director.script == changed)

        let proposal = try await client.tool("stage_shot_plan", protocolPlan("retry"))
        let approvedID = try #require(proposal.value["id"] as? String)
        #expect(proposal.value["status"] as? String == "pending_review" && f.director.script == changed)
        await f.workspace.accept(connection, id: approvedID)
        let approved = try await client.tool("get_operation_status", ["id": approvedID])
        let plan = try #require(f.director.script)
        #expect(!approved.failed && approved.value["status"] as? String == "applied")
        #expect(plan.shots.map(\.title) == ["Opening", "Detail", "Cutaway"] && plan.shots[2].line.isEmpty)
        #expect(Set(plan.shots.map(\.id)).count == 3 && !plan.shots.contains { $0.id == old.shots[0].id })
        #expect(plan.shots.allSatisfy { $0.takes == 0 && !$0.good })
        #expect(f.reader.draft == "Separate local draft" && !f.reader.active && !f.director.isRecording)

        let pending = try await client.tool("stage_shot_plan", protocolPlan("disconnect", title: "Do not load"))
        let pendingID = try #require(pending.value["id"] as? String)
        client.stop()
        try await client.waitUntilIdle()
        #expect(f.workspace.clients.isEmpty)
        await f.workspace.accept(connection, id: pendingID)
        #expect(f.director.script == plan && connection.outcomes[pendingID]?["status"] as? String == "cancelled")

        // The approved plan continues locally after the simulated client closes.
        try f.director.doneAndNext()
        #expect(f.director.script?.shots.map(\.good) == [true, false, false])
        #expect(f.director.shot?.id == plan.shots[1].id && !f.director.isRecording)
        let reconnect = f.client()
        _ = try await reconnect.result("initialize", params: ["protocolVersion": "2025-11-25"])
        let oldOperation = try await reconnect.tool("get_operation_status", ["id": approvedID])
        #expect(oldOperation.failed && oldOperation.value["code"] as? String == "unknown_operation")
        let refreshed = try await reconnect.tool("get_studio_status")
        #expect(!refreshed.failed && refreshed.value["snapshotRef"] as? String != firstSnapshot)
    }
}

@Test @MainActor func inProcessMCPModernReviewedLightReadbackAndOptOut() async throws {
    try await withProtocolWorkflow { f in
        let lamp = ProtocolLamp()
        f.director.lighting.register(lamp)
        let endpoint = try #require(lamp.endpoints.first)
        f.director.lighting.bind("key", to: endpoint.id)
        let client = f.client()
        let discovery = try await client.result("server/discover")
        #expect((discovery["supportedVersions"] as? [String])?.first == "2026-07-28")
        #expect(discovery["resultType"] as? String == "complete")
        let listing = try await client.result("tools/list", params: ["_meta": protocolMetadata])
        #expect((listing["tools"] as? [WorkflowJSON])?.count == 11)

        let status = try await client.tool("get_studio_status", modern: true)
        let snapshot = try #require(status.value["snapshotRef"] as? String)
        let lights = try await client.tool("get_lights", ["snapshotRef": snapshot], modern: true)
        let row = try #require((lights.value["lights"] as? [WorkflowJSON])?.first)
        let handle = try #require(row["handle"] as? String)
        let publicBytes = try JSONSerialization.data(withJSONObject: lights.value)
        #expect(!String(decoding: publicBytes, as: UTF8.self).contains("private-"))
        #expect(row["brightness"] as? Int == 60 && lamp.writes == 0)

        let proposal = try await client.tool("propose_adjustments", [
            "requestId": "reviewed-light", "snapshotRef": snapshot, "camera": [],
            "lights": [["handle": handle, "brightness": 40]]
        ], modern: true)
        let proposalID = try #require(proposal.value["id"] as? String)
        let connection = try f.connection(client)
        #expect(!proposal.failed && proposal.value["status"] as? String == "pending_review")
        #expect(lamp.writes == 0 && lamp.reading.brightness == 60)
        await f.workspace.accept(connection, id: proposalID)
        let outcome = try await client.tool("get_operation_status", ["id": proposalID], modern: true)
        #expect(!outcome.failed && outcome.value["status"] as? String == "applied")
        #expect((outcome.value["confirmed"] as? [WorkflowJSON])?.count == 1)
        #expect(lamp.writes == 1 && lamp.reading.brightness == 40)

        let refreshed = try await client.tool("get_studio_status", modern: true)
        let newSnapshot = try #require(refreshed.value["snapshotRef"] as? String)
        #expect(newSnapshot != snapshot)
        let readback = try await client.tool("get_lights", ["snapshotRef": newSnapshot], modern: true)
        let nextRow = try #require((readback.value["lights"] as? [WorkflowJSON])?.first)
        let newHandle = try #require(nextRow["handle"] as? String)
        #expect(nextRow["brightness"] as? Int == 40 && newHandle != handle)

        let pending = try await client.tool("propose_adjustments", [
            "requestId": "revoke", "snapshotRef": newSnapshot, "camera": [],
            "lights": [["handle": newHandle, "brightness": 35]]
        ], modern: true)
        let pendingID = try #require(pending.value["id"] as? String)
        f.director.lighting.allowAI(false, for: endpoint.id)
        await f.workspace.accept(connection, id: pendingID)
        let revoked = try await client.tool("get_operation_status", ["id": pendingID], modern: true)
        #expect(revoked.value["status"] as? String == "stale_snapshot")
        #expect(lamp.writes == 1 && lamp.reading.brightness == 40)
        let deniedStatus = try await client.tool("get_studio_status", modern: true)
        let deniedSnapshot = try #require(deniedStatus.value["snapshotRef"] as? String)
        let deniedLights = try await client.tool("get_lights", ["snapshotRef": deniedSnapshot], modern: true)
        let deniedRow = try #require((deniedLights.value["lights"] as? [WorkflowJSON])?.first)
        let deniedHandle = try #require(deniedRow["handle"] as? String)
        #expect(deniedRow["locked"] as? Bool == true)
        let denied = try await client.tool("propose_adjustments", [
            "requestId": "denied", "snapshotRef": deniedSnapshot, "camera": [],
            "lights": [["handle": deniedHandle, "brightness": 30]]
        ], modern: true)
        #expect(denied.failed && denied.value["code"] as? String == "permission_denied")
        #expect(lamp.writes == 1 && !f.director.isRecording && !f.reader.active)
    }
}
