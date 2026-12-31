import Foundation
import StudioCore

extension Tests {
    /// Exercise direct reads and reviewed changes over the signed demo socket.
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
                let status = try tool("get_studio_status")
                guard status["mode"] as? String == "simulated", let ref = status["snapshotRef"] as? String,
                      let lamps = try tool("get_lights", ["snapshotRef": ref])["lights"] as? [AIJSON],
                      !lamps.isEmpty else { return false }
                print("ok    First request returned demo status and the snapshot included simulated lights")
                let draft = try tool("stage_prompter_draft", ["text": "Offline check", "requestId": "draft"])
                guard draft["status"] as? String == "pending_review", let op = draft["id"] as? String,
                      DispatchQueue.main.sync(execute: {
                          guard let client = bridge.clients.first(where: { $0.pending?.id == op }),
                                bridge.reader.draft.isEmpty else { return false }
                          bridge.cancel(client, id: op)
                          return true
                      }), try tool("get_operation_status", ["id": op])["status"] as? String == "cancelled"
                else { return false }
                print("ok    Cancelled review left the reader unchanged")
                DispatchQueue.main.sync { bridge.disconnectAll() }
                let again = try tool("get_studio_status")
                guard again["mode"] as? String == "simulated", let fresh = again["snapshotRef"] as? String,
                      fresh != ref, try tool("get_operation_status", ["id": op])["code"] as? String == "unknown_operation"
                else { return false }
                print("ok    Reconnected directly without reusing previous reviews")
                DispatchQueue.main.sync { bridge.stop() }
                guard try tool("get_studio_status")["code"] as? String == "studio_unavailable" else { return false }
                print("ok    Turning off connections stopped access")
                return true
            }
            return passed && !store.prompter.active && store.prompter.draft.isEmpty && !store.director.isRecording
        } catch {
            print("FAIL  StudioMCP protocol check")
            return false
        }
    }
}
