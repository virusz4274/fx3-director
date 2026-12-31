import Foundation
import StudioBridge

typealias JSONObject = [String: Any]

private enum RequestID: Equatable {
    case number(Int), text(String)

    init?(_ value: Any?) {
        if let text = value as? String { self = .text(text) }
        else if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                let integer = n as? Int { self = .number(integer) }
        else { return nil }
    }

    var json: Any {
        switch self {
        case .number(let value): return value
        case .text(let value): return value
        }
    }
}

/// The client can keep sending pings and cancellations while a tool waits for
/// the studio. Protocol state and stdout are serialized by the lock. Only
/// the worker makes (bounded) synchronous requests to the studio.
final class MCPServer: @unchecked Sendable {
    static let version = "1.0.0"
    private static let modern = "2026-07-28"
    private static let legacy = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    private let info: [String: String]
    private static let capabilities: JSONObject = ["tools": JSONObject()]
    private let guidance: String
    private static let instructions = "Read studio status, equipment and exposure directly. Start with get_studio_status for a snapshotRef. Never infer camera recording from OBS or playback. Stills and setups require sharing on the Mac. Changes require Mac review."

    private struct Call {
        let id: RequestID
        let modern: Bool
        let name: String
        let data: Data
    }

    private let worker = DispatchQueue(label: "studio.mcp.request")
    private let lock = NSLock()
    private var initialized = false
    private var pending = [Call]()
    private var active: Call?
    private var cancelled = false
    private var closed = false
    private let label: String
    private let request: (Data) throws -> Data
    private let disconnect: () -> Void
    private let output: (Data) -> Void

    init(label: String, demo: Bool = false, request: @escaping (Data) throws -> Data, disconnect: @escaping () -> Void,
         output: @escaping (Data) -> Void) {
        info = ["name": demo ? "fx3-studio-demo" : "fx3-studio", "version": Self.version]
        guidance = (demo ? "Simulated equipment only. " : "") + Self.instructions
        self.label = label
        self.request = request
        self.disconnect = disconnect
        self.output = output
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        closed = true
        pending.removeAll()
        active = nil
        disconnect()
    }

    private func send(_ response: JSONObject) {
        guard var frame = try? JSONSerialization.data(withJSONObject: response, options: [.withoutEscapingSlashes, .sortedKeys]) else { return }
        frame.append(10)
        output(frame)
    }

    private func error(_ id: RequestID?, _ code: Int, _ message: String, data: JSONObject? = nil) {
        var detail: JSONObject = ["code": code, "message": message]
        if let data { detail["data"] = data }
        send(["jsonrpc": "2.0", "id": id?.json ?? NSNull(), "error": detail])
    }

    private func result(_ id: RequestID, modern: Bool, _ value: JSONObject) {
        var body = value
        if modern {
            body["resultType"] = "complete"
            body["_meta"] = ["io.modelcontextprotocol/serverInfo": info]
        }
        send(["jsonrpc": "2.0", "id": id.json, "result": body])
    }

    private func toolResult(_ id: RequestID, modern: Bool, _ value: JSONObject,
                            failed: Bool = true, jpeg: String? = nil) {
        guard let json = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return error(id, -32603, "Invalid tool response")
        }
        var content = [["type": "text", "text": String(decoding: json, as: UTF8.self)]]
        if let jpeg, !failed {
            content.append(["type": "image", "data": jpeg, "mimeType": "image/jpeg"])
        }
        result(id, modern: modern, ["content": content, "structuredContent": value, "isError": failed])
    }

    /// nil means a line exceeded the input limit. Never echo invalid messages.
    func receive(_ frame: Data?) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        guard let frame, String(data: frame, encoding: .utf8) != nil,
              let object = try? JSONSerialization.jsonObject(with: frame, options: .fragmentsAllowed)
        else { return error(nil, -32700, "Invalid or oversized JSON message") }
        guard let message = object as? JSONObject, message["jsonrpc"] as? String == "2.0",
              let method = message["method"] as? String else { return error(nil, -32600, "Invalid request") }
        let parameters = message["params"] ?? JSONObject()
        if message["id"] == nil {
            if method == "notifications/cancelled", let params = parameters as? JSONObject,
               let id = RequestID(params["requestId"]) {
                pending.removeAll { $0.id == id }
                if active?.id == id {
                    cancelled = true
                    disconnect()
                }
            }
            return
        }
        guard let id = RequestID(message["id"]) else { return error(nil, -32600, "Invalid request ID") }
        guard active?.id != id, !pending.contains(where: { $0.id == id }) else {
            return error(id, -32600, "Duplicate request ID")
        }
        guard let params = parameters as? JSONObject else { return error(id, -32602, "Expected object parameters") }
        if method == "server/discover" {
            return result(id, modern: true, ["supportedVersions": [Self.modern] + Self.legacy,
                                             "capabilities": Self.capabilities, "instructions": guidance,
                                             "ttlMs": 0, "cacheScope": "private"])
        }
        let meta = params["_meta"] as? JSONObject
        let versionKey = "io.modelcontextprotocol/protocolVersion"
        let modern = meta?[versionKey] != nil
        if modern {
            guard let version = meta?[versionKey] as? String,
                  meta?["io.modelcontextprotocol/clientCapabilities"] is JSONObject else {
                return error(id, -32602, "Missing MCP metadata")
            }
            guard version == Self.modern else {
                return error(id, -32022, "Unsupported protocol version",
                             data: ["requested": version, "supported": [Self.modern] + Self.legacy])
            }
        } else if method == "initialize" {
            guard !initialized, let proposed = params["protocolVersion"] as? String else {
                return error(id, -32602, "Expected a single initialization with protocolVersion")
            }
            initialized = true
            let version = Self.legacy.contains(proposed) ? proposed : Self.legacy[0]
            return result(id, modern: false, ["serverInfo": info, "protocolVersion": version,
                                               "capabilities": Self.capabilities, "instructions": guidance])
        } else if !initialized && method != "ping" {
            return error(id, -32602, "Initialize the client or supply MCP request metadata")
        }
        switch method {
        case "ping":
            result(id, modern: modern, [:])
        case "tools/list":
            guard params["cursor"] == nil || params["cursor"] is NSNull else { return error(id, -32602, "Invalid cursor") }
            var listing: JSONObject = ["tools": MCPTools.definitions]
            if modern {
                listing["ttlMs"] = 0
                listing["cacheScope"] = "private"
            }
            result(id, modern: modern, listing)
        case "tools/call":
            guard let name = params["name"] as? String, MCPTools.contains(name),
                  let args = (params["arguments"] ?? JSONObject()) as? JSONObject else {
                return error(id, -32602, "Unknown tool or malformed arguments")
            }
            guard MCPTools.valid(name, arguments: args) else {
                return toolResult(id, modern: modern, ["code": "invalid_arguments", "message": "Check the tool schema, limits and required fields."])
            }
            guard pending.count < 8 else {
                return toolResult(id, modern: modern, ["code": "busy", "message": "Wait for the current requests to finish."])
            }
            guard let data = try? Self.encode(tool: name, args: args, label: label) else {
                return error(id, -32602, "Invalid tool request")
            }
            pending.append(Call(id: id, modern: modern, name: name, data: data))
            startNext()
        default:
            error(id, -32601, "Method not found")
        }
    }

    static func encode(tool: String, args: JSONObject, label: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["tool": tool, "arguments": args, "label": label],
                                   options: [.withoutEscapingSlashes])
    }

    private func startNext() {
        guard !closed, active == nil, !pending.isEmpty else { return }
        let call = pending.removeFirst()
        active = call
        cancelled = false
        worker.async { [self] in
            let run = lock.withLock { !closed && !cancelled }
            let response = run ? try? request(call.data) : nil
            lock.lock()
            defer { lock.unlock() }
            guard !closed else { return }
            if !cancelled { finish(call, response) }
            active = nil
            startNext()
        }
    }

    private func finish(_ call: Call, _ response: Data?) {
        guard let response, let body = try? JSONSerialization.jsonObject(with: response) as? JSONObject,
              let value = body["result"] as? JSONObject, let failed = body["error"] as? Bool else {
            return toolResult(call.id, modern: call.modern, [
                "code": "studio_unavailable",
                "message": "Open FX3 Director and enable External assistants in Studio. Check pending reviews on the Mac before resubmitting."
            ])
        }
        let jpeg = call.name == "get_preview_frame" ? body["jpeg"] as? String : nil
        toolResult(call.id, modern: call.modern, value, failed: failed, jpeg: jpeg)
    }
}
