import Foundation
import StudioCore

struct CodexProvider: AIProvider {
    let id = "codex", label = "Codex"

    static let disabledFeatures = ["hooks", "plugins", "apps", "shell_tool", "shell_snapshot",
                                   "multi_agent", "code_mode", "code_mode_host", "view_image",
                                   "browser_use", "memories", "remote_plugin"]
    static func arguments(disabling servers: [String] = []) -> [String] {
        let overrides = ["sandbox_mode=\"read-only\"", "web_search=\"disabled\"",
                         "model_provider=\"openai\"", "approval_policy=\"never\"", "analytics.enabled=false"] +
            disabledFeatures.map { "features.\($0)=false" } + servers.map { "mcp_servers.\($0).enabled=false" }
        return ["app-server", "--stdio"] + overrides.flatMap { ["-c", $0] }
    }

    func discover() async throws -> AIModelCatalog {
        let binary = try AIRuntime.binary(id)
        let version = try await AIRuntime.version(binary, marker: "codex-cli")
        return try await AIRuntime.run(binary, Self.arguments(), seconds: 20) { pipe in
            let server = CodexSession(pipe)
            let account = try server.connect()
            return try AIModelCatalog(provider: id, scope: AIRuntime.scope(binary, version, account),
                                      models: server.models())
        }
    }

    func answer(_ query: AIQuery) async throws -> AIReply {
        let binary = try AIRuntime.binary(id)
        let version = try await AIRuntime.version(binary, marker: "codex-cli")
        // A CLI table override merges with user settings. Enumerate and disable each configured
        // server explicitly, then check the new process before opening an ephemeral thread.
        let servers = try await AIRuntime.run(binary, Self.arguments(), seconds: 15) { pipe in
            let session = CodexSession(pipe)
            let account = try session.connect()
            guard try AIRuntime.scope(binary, version, account) == query.job.scope else { throw AIError.accountChanged }
            return try session.enabledServers()
        }
        return try await AIRuntime.run(binary, Self.arguments(disabling: servers), seconds: 150) { pipe in
            let session = CodexSession(pipe)
            let account = try session.connect()
            guard try AIRuntime.scope(binary, version, account) == query.job.scope else { throw AIError.accountChanged }
            guard try session.enabledServers().isEmpty else { throw AIError.unsafeRuntime }
            return try session.answer(query)
        }
    }
}

final class CodexSession {
    private let stream: AIStream
    private var requestID = 0

    init(_ stream: AIStream) { self.stream = stream }

    private func receive() throws -> AIJSON {
        let row = try stream.next()
        // A server-initiated request may be an approval, dynamic tool, or credential prompt.
        guard row["id"] == nil || row["method"] == nil else { throw AIError.unsafeRuntime }
        if let error = row["error"] as? AIJSON {
            if error["code"] as? Int == 429 { throw AIError.quota }
            throw AIError.request
        }
        return row
    }

    private func call(_ method: String, _ params: AIJSON = [:]) throws -> AIJSON {
        requestID += 1
        try stream.send(["method": method, "id": requestID, "params": params])
        while true {
            let row = try receive()
            if row["id"] as? Int == requestID, let result = row["result"] as? AIJSON { return result }
            switch row["method"] as? String {
            case "model/rerouted": throw AIError.rerouted
            case "item/started", "item/completed", "turn/completed": throw AIError.protocolFailure
            default: continue
            }
        }
    }

    func connect() throws -> AIJSON {
        _ = try call("initialize", ["clientInfo": ["name": "fx3_director", "title": "FX3 Director", "version": "1"]])
        try stream.send(["method": "initialized", "params": AIJSON()])
        let result = try call("account/read", ["refreshToken": false])
        guard let account = result["account"] as? AIJSON else { throw AIError.signedOut }
        return account
    }

    func enabledServers() throws -> [String] {
        guard let config = try call("config/read", ["includeLayers": false])["config"] as? AIJSON,
              let flags = config["features"] as? AIJSON,
              CodexProvider.disabledFeatures.allSatisfy({ flags[$0] as? Bool == false }),
              config["web_search"] as? String == "disabled",
              config["model_provider"] as? String == "openai",
              config["openai_base_url"] as? String == nil else { throw AIError.unsafeRuntime }
        let servers = config["mcp_servers"] as? [String: AIJSON] ?? [:]
        let enabled = servers.compactMap { name, server in server["enabled"] as? Bool == false ? nil : name }
        guard enabled.allSatisfy({ $0.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil })
        else { throw AIError.unsafeRuntime }
        return enabled.sorted()
    }

    func models() throws -> [AIModel] {
        var result = [AIModel](), seen = Set<String>()
        var params: AIJSON = ["limit": 50, "includeHidden": false]
        while true {
            let page = try call("model/list", params)
            guard let rows = page["data"] as? [AIJSON] else { throw AIError.catalog }
            for row in rows where row["hidden"] as? Bool != true {
                guard let id = row["id"] as? String, let model = row["model"] as? String,
                      let label = row["displayName"] as? String else { throw AIError.catalog }
                let efforts = (row["supportedReasoningEfforts"] as? [AIJSON] ?? []).compactMap { $0["reasoningEffort"] as? String }
                let modalities = row["inputModalities"] as? [String] ?? ["text"]
                result.append(AIModel(id: id, invocation: model, label: label, resolved: model,
                                      isDefault: row["isDefault"] as? Bool == true, efforts: efforts,
                                      defaultEffort: row["defaultReasoningEffort"] as? String,
                                      supportsText: modalities.contains("text"), imageLimit: modalities.contains("image") ? 3 : 0))
            }
            guard let cursor = page["nextCursor"] as? String else { return result }
            guard !cursor.isEmpty, seen.insert(cursor).inserted, seen.count <= 100 else { throw AIError.catalog }
            params["cursor"] = cursor
        }
    }

    func answer(_ query: AIQuery) throws -> AIReply {
        guard let model = query.job.model.invocation else { throw AIError.retired }
        let start = try call("thread/start", ["model": model, "modelProvider": "openai", "ephemeral": true,
                                              "sandbox": "read-only", "approvalPolicy": "never",
                                              "baseInstructions": "Return only the requested JSON. Do not call tools."])
        guard let thread = start["thread"] as? AIJSON, let tid = thread["id"] as? String,
              thread["ephemeral"] as? Bool == true, start["approvalPolicy"] as? String == "never",
              let sandbox = start["sandbox"] as? AIJSON, sandbox["type"] as? String == "readOnly",
              sandbox["networkAccess"] as? Bool != true else { throw AIError.unsafeRuntime }
        guard let reported = start["model"] as? String, reported == model,
              start["modelProvider"] as? String == "openai" else { throw AIError.rerouted }
        let inputs: [AIJSON] = [["type": "text", "text": query.system + "\n\n" + query.text]] + query.images.map {
            ["type": "image", "url": "data:image/jpeg;base64," + $0.base64EncodedString()]
        }
        var params: AIJSON = ["threadId": tid, "input": inputs, "model": model,
                              "outputSchema": try JSONSerialization.jsonObject(with: Data(query.schema.utf8))]
        if let effort = query.job.selection.effort { params["effort"] = effort }
        guard let turn = try call("turn/start", params)["turn"] as? AIJSON,
              let turnID = turn["id"] as? String else { throw AIError.protocolFailure }
        var final: Data?, tokens: Int?, complete = false
        defer {
            if !complete {
                (stream as? AIPipe)?.interrupt(["id": requestID + 1, "method": "turn/interrupt",
                                               "params": ["threadId": tid, "turnId": turnID]])
            }
        }
        while true {
            let row = try receive()
            guard let body = row["params"] as? AIJSON, body["threadId"] as? String == tid else { continue }
            let method = row["method"] as? String
            if method == "turn/completed" {
                guard let turn = body["turn"] as? AIJSON, turn["id"] as? String == turnID else { continue }
                complete = true
                if let error = turn["error"] as? AIJSON, error["codexErrorInfo"] as? String == "usageLimitExceeded" { throw AIError.quota }
                guard turn["status"] as? String == "completed", let final else { throw AIError.request }
                return AIReply(answer: final, model: reported, tokens: tokens)
            }
            guard body["turnId"] as? String == turnID else { continue }
            switch method {
            case "model/rerouted": throw AIError.rerouted
            case "thread/tokenUsage/updated":
                tokens = ((body["tokenUsage"] as? AIJSON)?["total"] as? AIJSON)?["totalTokens"] as? Int
            case "item/started", "item/completed":
                guard let item = body["item"] as? AIJSON, let type = item["type"] as? String,
                      ["userMessage", "reasoning", "agentMessage"].contains(type) else { throw AIError.unsafeRuntime }
                if method == "item/completed", type == "agentMessage", item["phase"] as? String == "final_answer",
                   let text = item["text"] as? String {
                    guard final == nil else { throw AIError.invalidAnswer }
                    final = Data(text.utf8)
                }
            default: continue
            }
        }
    }
}
