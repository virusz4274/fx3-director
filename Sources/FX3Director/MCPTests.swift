import Foundation
import StudioCore

extension Tests {
    /// Exercise the two signed executables over the demo socket. Authorize only
    /// the pairing code returned by our own child process, in this offline Store.
    static func mcp() async -> Bool {
        guard StudioStorage.offline else { return false }
        let store = Store()
        let bridge = store.assistants
        let setup = MCPSetup(demo: true)
        guard bridge.demo, setup.installed else { print("FAIL  Missing packaged StudioMCP"); return false }
        bridge.enable()
        defer { bridge.stop(); store.director.lighting.shutdown() }
        guard bridge.running, await setup.check() else { print("FAIL  Check the demo socket and app signature"); return false }
        print("ok    Packaged helper and app signatures")
        await store.director.lighting.prepareDemoLights()
        guard !store.director.lighting.endpoints.isEmpty else { return false }
        do {
            let passed = try await AIRuntime.run(setup.helper, setup.args(.codex), seconds: 12) { pipe in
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
                guard let tools = catalogue["tools"] as? [AIJSON], tools.count == 10 else { return false }
                print("ok    Ten studio tools discovered")
                let first = try tool("get_studio_status")
                guard first["code"] as? String == "approval_required", let prompt = first["message"] as? String,
                      let id = DispatchQueue.main.sync(execute: { () -> UUID? in
                          guard let client = bridge.clients.first(where: { prompt.contains($0.code) }) else { return nil }
                          bridge.approve(client)
                          return client.id
                      }) else { return false }
                let status = try tool("get_studio_status")
                guard status["mode"] as? String == "simulated", let ref = status["snapshotRef"] as? String,
                      let lamps = try tool("get_lights", ["snapshotRef": ref])["lights"] as? [AIJSON],
                      !lamps.isEmpty else { return false }
                print("ok    Approved demo session read simulated lights")
                let draft = try tool("stage_prompter_draft", ["text": "Offline check", "requestId": "draft"])
                guard draft["status"] as? String == "pending_review", let op = draft["id"] as? String,
                      DispatchQueue.main.sync(execute: {
                          guard let client = bridge.clients.first(where: { $0.id == id }),
                                client.pending?.id == op, bridge.reader.draft.isEmpty else { return false }
                          bridge.cancel(client, id: op)
                          return true
                      }), try tool("get_operation_status", ["id": op])["status"] as? String == "cancelled"
                else { return false }
                print("ok    Cancelled review left the reader unchanged")
                DispatchQueue.main.sync { bridge.revokeAll() }
                let again = try tool("get_studio_status")
                guard again["code"] as? String == "approval_required" && again["snapshotRef"] == nil else { return false }
                print("ok    Reconnection required fresh approval")
                return true
            }
            return passed && !store.prompter.active && store.prompter.draft.isEmpty && !store.director.isRecording
        } catch {
            print("FAIL  StudioMCP protocol check")
            return false
        }
    }
}
