import Foundation
import Darwin
import StudioBridge
import Testing
@testable import StudioMCP

private let metadata: JSONObject = [
    "io.modelcontextprotocol/protocolVersion": "2026-07-28",
    "io.modelcontextprotocol/clientCapabilities": JSONObject()
]

private final class Client {
    private let lock = NSLock()
    private let sent = DispatchSemaphore(value: 0)
    private var responses = [Data]()
    private(set) var server: MCPServer!

    init(demo: Bool = false, disconnect: @escaping () -> Void = {}, request: @escaping (Data) throws -> Data = { _ in
        Issue.record("Unexpected bridge request")
        return Data()
    }) {
        server = MCPServer(label: "codex", demo: demo, request: request, disconnect: disconnect) { [weak self] line in
            guard let self else { return }
            lock.withLock { self.responses.append(line) }
            sent.signal()
        }
    }

    func send(_ method: String, id: Any? = 1, params: JSONObject = [:]) throws {
        var body: JSONObject = ["jsonrpc": "2.0", "method": method, "params": params]
        body["id"] = id
        server.receive(try JSONSerialization.data(withJSONObject: body))
    }

    func next() throws -> JSONObject {
        guard sent.wait(timeout: .now() + 3) == .success else { throw CocoaError(.fileReadUnknown) }
        let response = lock.withLock { responses.removeFirst() }
        #expect(response.last == 10)
        #expect(!response.dropLast().contains(10))
        return try #require(JSONSerialization.jsonObject(with: response) as? JSONObject)
    }

    func result() throws -> JSONObject {
        let reply = try next()
        return try #require(reply["result"] as? JSONObject)
    }

    func errorCode() throws -> Int {
        let reply = try next()
        return try #require((reply["error"] as? JSONObject)?["code"] as? Int)
    }
}

@Test func legacyDiscoveryHasNoDeviceOrModelDependency() throws {
    for version in ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25", "future"] {
        let client = Client()
        try client.send("initialize", params: ["protocolVersion": version])
        let initResult = try client.result()
        #expect(initResult["protocolVersion"] as? String == (version == "future" ? "2025-11-25" : version))
        #expect(initResult["resultType"] == nil)
        try client.send("notifications/initialized", id: nil)
        try client.send("tools/list")
        let result = try client.result()
        #expect(result["ttlMs"] == nil)
        #expect(result["cacheScope"] == nil)
        let tools = try #require(result["tools"] as? [JSONObject])
        #expect(tools.compactMap { $0["name"] as? String } == [
            "get_studio_status", "get_camera_settings", "get_lights", "compare_scene", "get_frame_stats",
            "get_preview_frame", "propose_adjustments", "propose_scene", "stage_prompter_draft", "stage_shot_plan",
            "get_operation_status"
        ])
        for tool in tools {
            let schema = try #require(tool["inputSchema"] as? JSONObject)
            #expect(schema["additionalProperties"] as? Bool == false)
        }
        try client.send("tools/call", params: ["name": "_health"])
        #expect(try client.errorCode() == -32602)
        try client.send("resources/list")
        #expect(try client.errorCode() == -32601)
    }
}

@Test func modernToolRequestsRequireMetadataAfterDiscovery() throws {
    let client = Client(demo: true)
    try client.send("server/discover")
    let discovery = try client.result()
    let info = (discovery["_meta"] as? JSONObject)?["io.modelcontextprotocol/serverInfo"] as? JSONObject
    #expect(info?["name"] as? String == "fx3-studio-demo")
    #expect(discovery["resultType"] as? String == "complete")
    #expect((discovery["supportedVersions"] as? [String])?.first == "2026-07-28")
    #expect(discovery["ttlMs"] as? Int == 0)
    #expect(discovery["cacheScope"] as? String == "private")
    try client.send("tools/list")
    #expect(try client.errorCode() == -32602)
    var meta = metadata
    meta["io.modelcontextprotocol/protocolVersion"] = "unknown"
    try client.send("tools/list", params: ["_meta": meta])
    #expect(try client.errorCode() == -32022)
    try client.send("tools/list", params: ["_meta": metadata, "cursor": NSNull()])
    let listing = try client.result()
    #expect(listing["resultType"] as? String == "complete")
    #expect(listing["ttlMs"] as? Int == 0)
    #expect(listing["cacheScope"] as? String == "private")
    try client.send("tools/call", params: ["_meta": metadata, "name": "get_lights", "arguments": ["extra": true]])
    #expect(try client.result()["isError"] as? Bool == true)
}

@Test func validateExactlyTheExposedToolInputs() {
    func valid(_ light: JSONObject) -> Bool {
        MCPTools.valid("propose_adjustments", arguments: [
            "requestId": "1", "snapshotRef": "s", "lights": [light], "camera": []
        ])
    }
    #expect(valid(["handle": "a", "brightness": 50, "kelvin": 4500]))
    #expect(!valid(["handle": "a", "brightness": true]))
    #expect(!valid(["handle": "a", "brightness": 2.5]))
    #expect(!valid(["handle": "a", "brightness": 120]))
    #expect(!valid(["handle": "a", "brightness": 80, "power": true]))
    #expect(!valid(["handle": "a"]))
    #expect(!MCPTools.valid("stage_prompter_draft", arguments: ["requestId": "1", "text": String(repeating: "é", count: 17000)]))
    #expect(MCPTools.valid("stage_prompter_draft", arguments: ["requestId": "1", "text": "Line 1\nLine 2"]))
    #expect(!MCPTools.valid("propose_scene", arguments: ["sceneRef": "s", "snapshotRef": "r", "requestId": String(repeating: "x", count: 81)]))
    #expect(!MCPTools.valid("start_recording", arguments: [:]))
}

@Test func shotPlanSchemaIsTypedAndSilentShotsAreAllowed() throws {
    let definition = try #require(MCPTools.definitions.first { $0["name"] as? String == "stage_shot_plan" })
    let schema = try #require(definition["inputSchema"] as? JSONObject)
    let properties = try #require(schema["properties"] as? JSONObject)
    let shots = try #require(properties["shots"] as? JSONObject)
    let item = try #require(shots["items"] as? JSONObject)
    let fields = try #require(item["properties"] as? JSONObject)
    #expect(schema["additionalProperties"] as? Bool == false)
    #expect(item["additionalProperties"] as? Bool == false)
    #expect(Set(fields.keys) == ["title", "line", "framing", "light", "seconds"])
    #expect(shots["minItems"] as? Int == 1 && shots["maxItems"] as? Int == 50)
    for name in ["line", "framing", "light"] {
        #expect((fields[name] as? JSONObject)?["minLength"] as? Int == 0)
    }
    let titlePattern = try #require((properties["title"] as? JSONObject)?["pattern"] as? String)
    #expect((fields["title"] as? JSONObject)?["pattern"] as? String == titlePattern)
    #expect((properties["look"] as? JSONObject)?["minLength"] as? Int == 0)
    #expect((definition["annotations"] as? JSONObject)?["readOnlyHint"] as? Bool == false)
    let args: JSONObject = ["requestId": "one", "title": "Shoot", "look": "", "shots": [
        ["title": "Cutaway", "line": "", "framing": "", "light": "", "seconds": 3]
    ]]
    #expect(MCPTools.valid("stage_shot_plan", arguments: args))
    let pattern = try NSRegularExpression(pattern: titlePattern)
    for title in ["", " \t\n", "\u{0085}", "\u{00A0}\u{3000}", "\u{FEFF}", " A "] {
        var proposal = args
        proposal["title"] = title
        let matched = pattern.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)) != nil
        #expect(matched == MCPTools.valid("stage_shot_plan", arguments: proposal))
    }
}

@Test func shotPlansRejectInjectionAndEnforceDurationAndTransportBounds() throws {
    let shot: JSONObject = ["title": "A", "line": "", "framing": "", "light": "", "seconds": 3]
    func plan(_ shots: [JSONObject]) -> JSONObject {
        ["requestId": "one", "title": "Shoot", "look": "", "shots": shots]
    }
    func valid(_ args: JSONObject) -> Bool { MCPTools.valid("stage_shot_plan", arguments: args) }
    #expect(valid(plan([shot])))
    #expect(!valid(plan([])) && !valid(plan(Array(repeating: shot, count: 51))))
    for blank in ["", " \t\n", "\u{00A0}\u{3000}"] {
        var missingTitle = plan([shot]); missingTitle["title"] = blank
        #expect(!valid(missingTitle))
        var missingShotTitle = shot; missingShotTitle["title"] = blank
        #expect(!valid(plan([missingShotTitle])))
    }
    for (key, value) in [("id", UUID().uuidString as Any), ("takes", 99 as Any), ("good", true as Any),
                         ("selectedShotID", "injected" as Any), ("extra", "injected" as Any)] {
        var injected = shot
        injected[key] = value
        #expect(!valid(plan([injected])))
    }
    for key in ["id", "selectedShotID", "good", "takes"] {
        var injected = plan([shot])
        injected[key] = "injected"
        #expect(!valid(injected))
    }
    for value in [true as Any, 2.5 as Any, 0 as Any, 601 as Any, "3" as Any, NSNull() as Any] {
        var malformed = shot
        malformed["seconds"] = value
        #expect(!valid(plan([malformed])))
    }
    for key in ["title", "line", "framing", "light", "seconds"] {
        var missing = shot
        missing.removeValue(forKey: key)
        #expect(!valid(plan([missing])))
    }
    var long = shot
    long["title"] = String(repeating: "a", count: 251)
    #expect(!valid(plan([long])))
    long = shot; long["line"] = String(repeating: "a", count: 5001)
    #expect(!valid(plan([long])))
    long = shot; long["framing"] = String(repeating: "a", count: 1001)
    #expect(!valid(plan([long])))
    long = shot; long["light"] = String(repeating: "a", count: 1001)
    #expect(!valid(plan([long])))
    var invalidLook = plan([shot]); invalidLook["look"] = String(repeating: "a", count: 2001)
    #expect(!valid(invalidLook))

    var lengthy = shot; lengthy["seconds"] = 600
    #expect(valid(plan(Array(repeating: lengthy, count: 6))))
    #expect(!valid(plan(Array(repeating: lengthy, count: 7))))
    lengthy = shot
    // Use single-letter words to stay under the per-line limit while exceeding
    // 600 seconds at the Director's relaxed speech rate.
    lengthy["line"] = String(repeating: "a ", count: 1400)
    #expect(!valid(plan([lengthy])))
    lengthy["line"] = String(repeating: "a ", count: 1200)
    #expect(valid(plan([lengthy])))
    #expect(!valid(plan(Array(repeating: lengthy, count: 7))))

    var utf8 = shot; utf8["line"] = String(repeating: "界", count: 5000)
    #expect(!valid(plan(Array(repeating: utf8, count: 5))))
    var compact = shot; compact["line"] = String(repeating: "a", count: 5000)
    #expect(valid(plan(Array(repeating: compact, count: 13))))
    #expect(!valid(plan(Array(repeating: compact, count: 14))))
    let controls = String(repeating: "\u{1}", count: 5000)
    var escaped = shot; escaped["line"] = controls
    let expansion = plan(Array(repeating: escaped, count: 5))
    #expect(controls.utf8.count * 5 + "oneShoot".utf8.count + 5 < MCPTools.shotPlanTextByteLimit)
    #expect(try JSONSerialization.data(withJSONObject: expansion, options: .withoutEscapingSlashes).count > MCPTools.shotPlanSerializedLimit)
    #expect(!valid(expansion))
}

@Test func shotPlanDurationBoundsCountEveryReaderWhitespace() {
    func shot(_ words: Int, separatedBy separator: String, seconds: Int = 1) -> JSONObject {
        ["title": "A", "line": Array(repeating: "a", count: words).joined(separator: separator),
         "framing": "", "light": "", "seconds": seconds]
    }
    func valid(_ shots: [JSONObject]) -> Bool {
        MCPTools.valid("stage_shot_plan", arguments: ["requestId": "one", "title": "Shoot", "look": "", "shots": shots])
    }
    for separator in ["\n", "\t", "\u{00A0}", "\r\n", "\u{2028}"] {
        // 1,380 words at 2.3 words/second is exactly the 600-second limit.
        #expect(valid([shot(1380, separatedBy: separator)]))
        #expect(!valid([shot(1381, separatedBy: separator)]))

        // Both dialogue shots are below 600 seconds individually. Together
        // with five 600-second shots, one extra word exceeds 3,600 seconds.
        let fixed = Array(repeating: shot(0, separatedBy: separator, seconds: 600), count: 5)
        let half = shot(690, separatedBy: separator)
        let overHalf = shot(691, separatedBy: separator)
        #expect(valid(fixed + [half, half]))
        #expect(!valid(fixed + [half, overHalf]))
    }
}

@Test func whitespaceSeparatedOverlongDialogueNeverCrossesTheBridge() throws {
    let client = Client()
    for separator in ["\n", "\t", "\u{00A0}"] {
        let shot: JSONObject = ["title": "A", "line": Array(repeating: "a", count: 1381).joined(separator: separator),
                                "framing": "", "light": "", "seconds": 1]
        let args: JSONObject = ["requestId": "one", "title": "Shoot", "look": "", "shots": [shot]]
        try client.send("tools/call", params: ["_meta": metadata, "name": "stage_shot_plan", "arguments": args])
        let result = try client.result()
        #expect(result["isError"] as? Bool == true)
        #expect((result["structuredContent"] as? JSONObject)?["code"] as? String == "invalid_arguments")
    }
}

@Test func shotPlanInjectionIsRejectedBeforeCrossingTheBridge() throws {
    let client = Client()
    let injected: JSONObject = ["requestId": "one", "title": "Shoot", "look": "", "shots": [
        ["title": "A", "line": "", "framing": "", "light": "", "seconds": 3, "good": true]
    ]]
    try client.send("tools/call", params: ["_meta": metadata, "name": "stage_shot_plan", "arguments": injected])
    let result = try client.result()
    #expect(result["isError"] as? Bool == true)
    #expect((result["structuredContent"] as? JSONObject)?["code"] as? String == "invalid_arguments")
}

@Test func validatedShotPlanIsForwardedWithoutProgressFields() throws {
    let client = Client(request: { data in
        let call = try #require(JSONSerialization.jsonObject(with: data) as? JSONObject)
        #expect(call["tool"] as? String == "stage_shot_plan")
        let args = try #require(call["arguments"] as? JSONObject)
        let shot = try #require((args["shots"] as? [JSONObject])?.first)
        #expect(shot["line"] as? String == "")
        #expect(shot["id"] == nil && shot["takes"] == nil && shot["good"] == nil)
        return Data(#"{"result":{"status":"pending_review"},"error":false}"#.utf8)
    })
    let args: JSONObject = ["requestId": "one", "title": "Shoot", "look": "", "shots": [
        ["title": "Cutaway", "line": "", "framing": "", "light": "", "seconds": 3]
    ]]
    try client.send("tools/call", params: ["_meta": metadata, "name": "stage_shot_plan", "arguments": args])
    let result = try client.result()
    #expect(result["isError"] as? Bool == false)
    #expect((result["structuredContent"] as? JSONObject)?["status"] as? String == "pending_review")
}

@Test func bridgeUsesOnlyValidatedFieldsAndOneExplicitImageTool() throws {
    let client = Client(request: { data in
        let call = try #require(JSONSerialization.jsonObject(with: data) as? JSONObject)
        #expect(Set(call.keys) == ["label", "arguments", "tool"])
        #expect(call["label"] as? String == "codex")
        let failed = call["tool"] as? String == "get_lights"
        return try JSONSerialization.data(withJSONObject: [
            "error": failed, "result": ["code": failed ? "approval_required" : "ok"], "jpeg": "/9j/2Q=="
        ])
    })
    for name in ["get_lights", "get_studio_status", "get_preview_frame"] {
        try client.send("tools/call", id: name, params: ["_meta": metadata, "name": name])
        let reply = try client.next()
        #expect(reply["id"] as? String == name)
        let result = try #require(reply["result"] as? JSONObject)
        let blocks = try #require(result["content"] as? [JSONObject])
        #expect(result["isError"] as? Bool == (name == "get_lights"))
        #expect((result["structuredContent"] as? JSONObject)?["jpeg"] == nil)
        #expect(blocks.count == (name == "get_preview_frame" ? 2 : 1))
        if name == "get_preview_frame" { #expect(blocks.last?["mimeType"] as? String == "image/jpeg") }
    }
}

@Test func offlineBridgeReturnsAnActionableToolError() throws {
    let client = Client(request: { _ in throw CocoaError(.fileNoSuchFile) })
    try client.send("tools/call", params: ["_meta": metadata, "name": "get_studio_status"])
    let result = try client.result()
    #expect(result["isError"] as? Bool == true)
    #expect((result["structuredContent"] as? JSONObject)?["code"] as? String == "studio_unavailable")
}

@Test func framingLimitsMalformedIDsAndOptions() throws {
    let client = Client()
    var input = MCPInput()
    input.feed(Data(repeating: 65, count: MCPInput.limit + 1), receive: client.server.receive)
    input.feed(Data("discard\n{bad}\n{\"jsonrpc\":\"2.0\",\"method\":\"ping\",".utf8), receive: client.server.receive)
    input.feed(Data("\"id\":7}\n".utf8), receive: client.server.receive)
    #expect(try client.errorCode() == -32700)
    #expect(try client.errorCode() == -32700)
    #expect(try client.next()["id"] as? Int == 7)
    try client.send("ping", id: false)
    #expect(try client.errorCode() == -32600)
    #expect(MCPOptions(["--label", "claude", "--demo"])?.demo == true)
    #expect(MCPOptions(["--check"])?.check == true)
    #expect(MCPOptions(["--label", "spoof"]) == nil)
    #expect(MCPOptions(["--demo", "--demo"]) == nil)
    #expect(MCPOptions(["--demo", "--live"]) == nil)
}

@Test @MainActor func privateSelfTestArgumentIsExplicitDemoOnlyAndFailsClosed() throws {
    let fixture = try StudioSelfTestEndpoint.create()
    let socket = StudioSocketServer(testEndpoint: fixture)
    defer { socket.stop(); _ = fixture.removeDirectoryIfEmpty() }
    let path = fixture.socketPath
    // A syntactically valid but absent socket is not accepted either.
    #expect(MCPOptions(["--demo", "--self-test-socket", path]) == nil)
    #expect(MCPOptions(["--self-test-socket", path]) == nil)
    try socket.start(demo: true, onRequest: { _, data in data }, onDisconnect: { _ in })
    let check = try #require(MCPOptions(["--demo", "--self-test-socket", path, "--check"]))
    #expect(check.demo && check.check && check.selfTestEndpoint?.socketPath == path)
    let rpc = try #require(MCPOptions(["--self-test-socket", path, "--label", "codex", "--demo"]))
    #expect(rpc.demo && !rpc.check && rpc.label == "codex" && rpc.selfTestEndpoint?.socketPath == path)
    for args in [
        ["--self-test-socket", path],
        ["--self-test-socket", path, "--check"],
        ["--demo", "--self-test-socket"],
        ["--demo", "--self-test-socket", ""],
        ["--demo", "--self-test-socket", "relative/demo.sock"],
        ["--demo", "--self-test-socket", path, "--self-test-socket", path],
        ["--demo", "--self-test-socket", path + "/extra"],
        ["--demo", "--self-test-socket", path.replacingOccurrences(of: "demo.sock", with: "studio.sock")],
        ["--demo", "--self-test-socket", String(repeating: "x", count: 200)]
    ] { #expect(MCPOptions(args) == nil) }

    var info = stat(), directory = stat()
    try #require(lstat(path, &info) == 0 && info.st_mode == S_IFSOCK | 0o600)
    let original = info
    try #require(lstat(fixture.directoryPath, &directory) == 0)
    defer {
        var current = stat()
        if lstat(fixture.directoryPath, &current) == 0, current.st_dev == directory.st_dev,
           current.st_ino == directory.st_ino, current.st_mode & S_IFMT == S_IFDIR {
            _ = chmod(fixture.directoryPath, 0o700)
        }
        if lstat(path, &current) == 0, current.st_dev == original.st_dev,
           current.st_ino == original.st_ino, current.st_mode & S_IFMT == S_IFSOCK { _ = chmod(path, 0o600) }
    }
    try #require(chmod(path, 0o666) == 0)
    #expect(MCPOptions(["--demo", "--self-test-socket", path]) == nil)
    try #require(lstat(path, &info) == 0 && info.st_dev == original.st_dev && info.st_ino == original.st_ino)
    try #require(chmod(path, 0o600) == 0)
    try #require(chmod(fixture.directoryPath, 0o755) == 0)
    #expect(MCPOptions(["--demo", "--self-test-socket", path]) == nil)
    try #require(chmod(fixture.directoryPath, 0o700) == 0)

    let ordinary = try #require(MCPOptions(["--demo", "--label", "claude"]))
    #expect(ordinary.demo && ordinary.label == "claude" && ordinary.selfTestEndpoint == nil)
    #expect(MCPOptions([])?.selfTestEndpoint == nil)
}

@Test func cancellationDropsPendingCallsAndReleasesTheActiveSocket() throws {
    let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    let client = Client(disconnect: { release.signal() }) { data in
        let call = try #require(JSONSerialization.jsonObject(with: data) as? JSONObject)
        if call["tool"] as? String == "get_preview_frame" {
            started.signal()
            #expect(release.wait(timeout: .now() + 3) == .success)
        }
        return Data(#"{"result":{},"error":false}"#.utf8)
    }
    try client.send("tools/call", id: 1, params: ["_meta": metadata, "name": "get_preview_frame"])
    #expect(started.wait(timeout: .now() + 3) == .success)
    try client.send("tools/call", id: 2, params: ["_meta": metadata, "name": "get_lights"])
    try client.send("notifications/cancelled", id: nil, params: ["requestId": 2])
    try client.send("notifications/cancelled", id: nil, params: ["requestId": 1])
    try client.send("tools/call", id: 3, params: ["_meta": metadata, "name": "get_studio_status"])
    #expect(try client.next()["id"] as? Int == 3)
    client.server.stop()
}
