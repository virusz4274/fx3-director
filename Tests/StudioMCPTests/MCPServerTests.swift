import Foundation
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
            "get_preview_frame", "propose_adjustments", "propose_scene", "stage_prompter_draft", "get_operation_status"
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
