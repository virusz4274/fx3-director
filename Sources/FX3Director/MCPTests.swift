import Foundation
import Darwin
import StudioBridge
import StudioCore

extension Tests {
    /// Exercise direct reads and reviewed changes over the signed demo socket.
    static func mcp() async -> Bool {
        guard StudioStorage.offline else { return false }
        do {
            let endpoint = try StudioSelfTestEndpoint.create()
            let passed = await mcp(endpoint: endpoint)
            let cleaned = endpoint.removeDirectoryIfEmpty()
            if !cleaned { print("FAIL  Private MCP test directory changed or was not empty; preserved") }
            return passed && cleaned
        } catch {
            print("FAIL  Couldn’t create a private MCP test endpoint")
            return false
        }
    }

    private static func mcp(endpoint: StudioSelfTestEndpoint) async -> Bool {
        let store = Store(assistantSocket: StudioSocketServer(testEndpoint: endpoint))
        let bridge = store.assistants
        let setup = MCPSetup(demo: true)
        guard bridge.demo, setup.installed else { print("FAIL  Missing packaged StudioMCP"); return false }
        bridge.enable()
        defer { bridge.stop(); store.director.lighting.shutdown() }
        guard bridge.running, await setup.check(selfTestEndpoint: endpoint) else {
            print("FAIL  Check the private demo socket and app signature"); return false
        }
        print("ok    Packaged helper and app signatures")
        await store.director.lighting.prepareDemoLights()
        guard !store.director.lighting.endpoints.isEmpty else { return false }
        let localDraft = "Keep this separate offline draft"
        store.prompter.draft = localDraft
        do {
            let arguments = try setup.selfTestArgs(endpoint, client: .codex)
            let passed = try await MCPSelfTestRunner.run(setup.helper, arguments, endpoint: endpoint, seconds: 12) { pipe in
                var number = 0
                func rpc(_ method: String, _ params: AIJSON) throws -> AIJSON {
                    number += 1
                    try pipe.send(["jsonrpc": "2.0", "id": number, "method": method, "params": params])
                    let response = try pipe.next()
                    guard response["id"] as? Int == number, let value = response["result"] as? AIJSON
                    else { throw AIError.protocolFailure }
                    return value
                }
                func tool(_ name: String, _ args: AIJSON = [:]) throws -> AIJSON {
                    let result = try rpc("tools/call", ["name": name, "arguments": args])
                    guard let data = result["structuredContent"] as? AIJSON else { throw AIError.protocolFailure }
                    return data
                }
                _ = try rpc("initialize", ["protocolVersion": "2025-11-25", "capabilities": AIJSON(),
                                            "clientInfo": ["name": "demo", "version": "1"]])
                try pipe.send(["jsonrpc": "2.0", "method": "notifications/initialized"])
                let catalogue = try rpc("tools/list", [:])
                guard let tools = catalogue["tools"] as? [AIJSON], tools.count == 11,
                      tools.contains(where: { $0["name"] as? String == "stage_shot_plan" }) else { return false }
                print("ok    Eleven studio tools discovered")
                let status = try tool("get_studio_status")
                guard status["mode"] as? String == "simulated", let ref = status["snapshotRef"] as? String,
                      let lamps = try tool("get_lights", ["snapshotRef": ref])["lights"] as? [AIJSON],
                      !lamps.isEmpty else { return false }
                print("ok    First request returned demo status and the snapshot included simulated lights")
                let draft = try tool("stage_prompter_draft", ["text": "Offline check", "requestId": "draft"])
                guard draft["status"] as? String == "pending_review", let op = draft["id"] as? String,
                      DispatchQueue.main.sync(execute: {
                          guard let client = bridge.clients.first(where: { $0.pending?.id == op }),
                                bridge.reader.draft == localDraft else { return false }
                          bridge.cancel(client, id: op)
                          return true
                      }), try tool("get_operation_status", ["id": op])["status"] as? String == "cancelled"
                else { return false }
                print("ok    Cancelled review left the reader unchanged")
                let proposal = try tool("stage_shot_plan", ["requestId": "plan", "title": "Offline plan", "look": "",
                    "shots": [["title": "Silent shot", "line": "", "framing": "", "light": "", "seconds": 3]]])
                guard proposal["status"] as? String == "pending_review", let planID = proposal["id"] as? String,
                      DispatchQueue.main.sync(execute: {
                          guard let client = bridge.clients.first(where: { $0.pending?.id == planID }),
                                store.director.script == nil, bridge.reader.draft == localDraft else { return false }
                          bridge.cancel(client, id: planID)
                          return true
                      }), try tool("get_operation_status", ["id": planID])["status"] as? String == "cancelled"
                else { return false }
                print("ok    Cancelled silent shot plan left Director and the reader unchanged")
                let oldID = DispatchQueue.main.sync {
                    let old = Shot(title: "Before", line: "", framing: "", light: "", seconds: 3)
                    store.director.script = Script(title: "Previous", look: "", shots: [old])
                    return old.id
                }
                let accepted = try tool("stage_shot_plan", ["requestId": "plan-accept", "title": "Approved offline plan", "look": "",
                    "shots": [["title": "Opening", "line": "Hello", "framing": "", "light": "", "seconds": 5],
                              ["title": "Cutaway", "line": "", "framing": "", "light": "", "seconds": 3]]])
                guard accepted["status"] as? String == "pending_review", let acceptedID = accepted["id"] as? String else { return false }
                let completed = DispatchSemaphore(value: 0)
                Task { @MainActor in
                    defer { completed.signal() }
                    guard let client = bridge.clients.first(where: { $0.pending?.id == acceptedID }) else { return }
                    await bridge.accept(client, id: acceptedID)
                }
                guard completed.wait(timeout: .now() + 3) == .success,
                      try tool("get_operation_status", ["id": acceptedID])["status"] as? String == "applied",
                      DispatchQueue.main.sync(execute: {
                          guard let script = store.director.script, script.title == "Approved offline plan",
                                script.shots.count == 2, Set(script.shots.map(\.id)).count == 2,
                                script.shots.allSatisfy({ $0.id != oldID && $0.takes == 0 && !$0.good }),
                                script.shots[1].line.isEmpty else { return false }
                          return bridge.reader.draft == localDraft && !bridge.reader.active && !store.director.isRecording
                      }) else { return false }
                print("ok    Approved plan received fresh shot IDs without recording or changing My script")
                DispatchQueue.main.sync { bridge.disconnectAll() }
                let again = try tool("get_studio_status")
                guard again["mode"] as? String == "simulated", let fresh = again["snapshotRef"] as? String,
                      fresh != ref, try tool("get_operation_status", ["id": op])["code"] as? String == "unknown_operation"
                else { return false }
                print("ok    Reconnected directly without reusing previous reviews")
                DispatchQueue.main.sync { bridge.stop() }
                guard try tool("get_studio_status")["code"] as? String == "studio_unavailable" else { return false }
                print("ok    Turning off connections stopped access")
                // Close stdin and observe helper exit before the fixture can be removed.
                let (exitStatus, trailing) = try pipe.readExit()
                return exitStatus == 0 && trailing.isEmpty
            }
            return passed && !store.prompter.active && store.prompter.draft == localDraft && !store.director.isRecording
        } catch {
            print("FAIL  StudioMCP protocol check")
            return false
        }
    }
}

/// Only the packaged smoke test uses this runner. It has its own explicitly
/// isolated working directory/environment and waits for the child to exit on
/// every success, failure, timeout and cancellation path before returning.
enum MCPSelfTestRunner {
    static func run<T: Sendable>(_ binary: URL, _ arguments: [String], endpoint: StudioSelfTestEndpoint,
                                 seconds: Int, _ work: @escaping @Sendable (MCPSelfTestPipe) throws -> T) async throws -> T {
        let cancellation = MCPSelfTestCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let value: T = try {
                            try endpoint.validateSocket()
                            let pipe = try MCPSelfTestPipe(binary, arguments, endpoint: endpoint, seconds: seconds,
                                                           cancellation: cancellation)
                            defer { pipe.close() }
                            let result = try work(pipe)
                            try pipe.check()
                            return result
                        }()
                        if cancellation.cancelled { throw CancellationError() }
                        continuation.resume(returning: value)
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: { cancellation.cancel() }
    }
}

fileprivate final class MCPSelfTestCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    var cancelled: Bool { lock.withLock { stopped } }
    func cancel() { lock.withLock { stopped = true } }
}

final class MCPSelfTestPipe: AIStream {
    private let process = Process()
    private let input = Pipe(), output = Pipe()
    private let cancellation: MCPSelfTestCancellation
    private let deadline: ContinuousClock.Instant
    private var pending = Data()
    private var total = 0
    private var inputOpen = true
    private var reader: Int32 { output.fileHandleForReading.fileDescriptor }
    private var writer: Int32 { input.fileHandleForWriting.fileDescriptor }

    fileprivate init(_ binary: URL, _ arguments: [String], endpoint: StudioSelfTestEndpoint, seconds: Int,
                     cancellation: MCPSelfTestCancellation) throws {
        self.cancellation = cancellation
        deadline = .now + .seconds(seconds)
        try check()
        try endpoint.validateSocket()
        process.currentDirectoryURL = URL(fileURLWithPath: endpoint.directoryPath, isDirectory: true)
        process.executableURL = binary
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": endpoint.directoryPath,
                               "CFFIXED_USER_HOME": endpoint.directoryPath, "TMPDIR": endpoint.directoryPath]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard fcntl(writer, F_SETNOSIGPIPE, 1) != -1,
              fcntl(writer, F_SETFL, O_NONBLOCK) != -1, fcntl(reader, F_SETFL, O_NONBLOCK) != -1 else {
            throw AIError.request
        }
        try process.run()
    }

    func check() throws {
        if cancellation.cancelled { throw CancellationError() }
        if ContinuousClock.now >= deadline { throw AIError.timeout }
    }

    private func wait(_ fd: Int32, _ flags: Int32) throws {
        var descriptor = pollfd(fd: fd, events: Int16(flags), revents: 0)
        while true {
            try check()
            let status = poll(&descriptor, 1, 50)
            if status > 0 { return }
            if status < 0 && errno != EINTR { throw AIError.request }
        }
    }

    func send(_ object: AIJSON) throws {
        let data = try JSONSerialization.data(withJSONObject: object) + Data([10])
        guard data.count < 16 << 20, inputOpen else { throw AIError.request }
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < bytes.count {
                try wait(writer, POLLOUT)
                let written = Darwin.write(writer, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if written > 0 { offset += written }
                else if errno != EAGAIN && errno != EINTR { throw AIError.request }
            }
        }
    }

    private func fill() throws -> Bool {
        var bytes = [UInt8](repeating: 0, count: 16384)
        while true {
            try wait(reader, POLLIN)
            let count = Darwin.read(reader, &bytes, bytes.count)
            if count == 0 { return false }
            if count < 0 {
                if errno == EAGAIN || errno == EINTR { continue }
                throw AIError.request
            }
            total += count
            guard total <= 24 << 20 else { throw AIError.protocolFailure }
            pending.append(contentsOf: bytes.prefix(count))
            return true
        }
    }

    func next() throws -> AIJSON {
        while true {
            try check()
            if let newline = pending.firstIndex(of: 10) {
                let line = pending[..<newline]
                pending.removeSubrange(...newline)
                if line.isEmpty { continue }
                guard let object = try? JSONSerialization.jsonObject(with: line) as? AIJSON else { throw AIError.protocolFailure }
                return object
            }
            guard try fill() else { throw AIError.request }
        }
    }

    func endInput() {
        guard inputOpen else { return }
        try? input.fileHandleForWriting.close()
        inputOpen = false
    }

    func readExit() throws -> (Int32, Data) {
        endInput()
        while try fill() {}
        while process.isRunning { try check(); usleep(5_000) }
        return (process.terminationStatus, pending)
    }

    fileprivate func close() {
        endInput()
        for _ in 0..<10 where process.isRunning { usleep(10_000) }
        if process.isRunning {
            process.terminate()
            for _ in 0..<20 where process.isRunning { usleep(10_000) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        process.waitUntilExit()
        try? output.fileHandleForReading.close()
    }
}
