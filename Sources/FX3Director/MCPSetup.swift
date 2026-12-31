import Foundation
import StudioBridge

/// Configuration changes only run after an explicit choice in the Mac sheet.
/// Use the client's own CLI for writes and never surface raw command output.
struct MCPSetup: Sendable {
    enum Client: String, CaseIterable {
        case codex, claude
        var name: String { self == .codex ? "Codex" : "Claude Code" }
    }
    enum Action: String, Identifiable {
        case add = "Add", repair = "Repair", remove = "Remove"
        var id: String { rawValue }
    }
    enum State: Equatable { case absent, same, moved, conflict }
    enum Issue: Error { case unreadable, conflict, unsuccessful, invalidTestEndpoint }
    let demo: Bool
    var helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/StudioMCP")
    var server: String { demo ? "fx3-studio-demo" : "fx3-studio" }
    var options: [String] { demo ? ["--demo"] : [] }
    var installed: Bool { FileManager.default.isExecutableFile(atPath: helper.path) }
    var verified: Bool { StudioBundle.containsVerifiedHelper(helper) }
    func args(_ client: Client) -> [String] { options + ["--label", client.rawValue] }

    func registration(_ client: Client, path: String? = nil) -> [String] {
        let scope = client == .claude ? ["--transport", "stdio", "--scope", "user"] : []
        return ["mcp", "add"] + scope + [server, "--", path ?? helper.path] + args(client)
    }

    func removal(_ client: Client) -> [String] {
        ["mcp", "remove"] + (client == .claude ? ["--scope", "user"] : []) + [server]
    }

    var genericConfig: String {
        let json: AIJSON = ["mcpServers": [server: ["command": helper.path, "args": options] as AIJSON]]
        let data = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    func command(_ client: Client) -> String {
        ([client.rawValue] + registration(client)).map { part in
            part == helper.path ? "'" + part.replacingOccurrences(of: "'", with: "'\\''") + "'" : part
        }.joined(separator: " ")
    }

    func check() async -> Bool {
        guard verified else { return false }
        let code = try? await AIRuntime.run(helper, options + ["--check"], seconds: 6) { try $0.readExit().0 }
        return code == 0
    }

    /// Deliberately separate from registration and ordinary connection checks:
    /// a test path is never inferred from the environment or persisted.
    func selfTestArgs(_ endpoint: StudioSelfTestEndpoint, client: Client? = nil) throws -> [String] {
        guard demo else { throw Issue.invalidTestEndpoint }
        try endpoint.validateDirectory()
        let operation = client.map { ["--label", $0.rawValue] } ?? ["--check"]
        return options + ["--self-test-socket", endpoint.socketPath] + operation
    }

    func check(selfTestEndpoint endpoint: StudioSelfTestEndpoint) async -> Bool {
        guard verified else { return false }
        do {
            let arguments = try selfTestArgs(endpoint)
            return try await MCPSelfTestRunner.run(helper, arguments, endpoint: endpoint, seconds: 6) {
                try $0.readExit().0 == 0
            }
        } catch { return false }
    }

    func state(_ entry: AIJSON?, client: Client, previous: String?) -> State {
        guard let entry else { return .absent }
        guard entry["type"] as? String == "stdio", let path = entry["command"] as? String,
              entry["args"] as? [String] == args(client) else { return .conflict }
        for (key, value) in entry where !["type", "command", "args"].contains(key) {
            if value is NSNull { continue }
            if key == "env", (value as? AIJSON)?.isEmpty == true { continue }
            if key == "env_vars", (value as? [String])?.isEmpty == true { continue }
            return .conflict
        }
        if path == helper.path { return .same }
        return path == previous ? .moved : .conflict
    }

    private func inspect(_ client: Client, binary: URL, previous: String?) async throws -> State {
        if client == .codex {
            // 'add' replaces a same-name Codex entry. Only an explicit "not found" permits creation.
            let (code, data) = try await AIRuntime.run(binary, ["mcp", "get", "--json", server],
                                                        seconds: 8, mergeDiagnostics: true) { try $0.readExit() }
            if code == 1 && String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                == "Error: No MCP server named '\(server)' found." { return .absent }
            guard code == 0, let json = try JSONSerialization.jsonObject(with: data) as? AIJSON,
                  json["name"] as? String == server, let entry = json["transport"] as? AIJSON else { throw Issue.unreadable }
            guard json["enabled"] as? Bool == true,
                  ["enabled_tools", "disabled_tools", "startup_timeout_sec", "tool_timeout_sec"].allSatisfy({
                      json[$0] == nil || json[$0] is NSNull
                  }) else { return .conflict }
            return state(entry, client: client, previous: previous)
        }
        // Claude's 'mcp get' can launch an existing server. Read just this
        // user-scope entry locally instead, including before a removal.
        let directory = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"] ?? NSHomeDirectory()
        guard directory.hasPrefix("/") else { throw Issue.unreadable }
        let url = URL(fileURLWithPath: directory).appendingPathComponent(".claude.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return .absent }
        guard let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? AIJSON else { throw Issue.unreadable }
        guard let value = json["mcpServers"] else { return .absent }
        guard let servers = value as? AIJSON else { throw Issue.unreadable }
        guard let field = servers[server] else { return .absent }
        guard let entry = field as? AIJSON else { return .conflict }
        return state(entry, client: client, previous: previous)
    }

    func perform(_ action: Action, client: Client) async -> String {
        let key = "studio.externalAssistants.\(server).\(client.rawValue)"
        let previous = UserDefaults.standard.string(forKey: key)
        do {
            let binary = try AIRuntime.binary(client.rawValue)
            _ = try await AIRuntime.version(binary, marker: client == .codex ? "codex-cli" : "Claude Code")
            let current = try await inspect(client, binary: binary, previous: previous)
            func run(_ arguments: [String]) async throws {
                let code = try await AIRuntime.run(binary, arguments, seconds: 12) { try $0.readExit().0 }
                guard code == 0 else { throw Issue.unsuccessful }
            }
            guard current != .conflict else { throw Issue.conflict }
            if action == .remove {
                if current != .absent { try await run(removal(client)) }
                guard try await inspect(client, binary: binary, previous: previous) == .absent else { throw Issue.unsuccessful }
                UserDefaults.standard.removeObject(forKey: key)
                return "Removed \(server) from \(client.name). Restart the client to finish."
            }
            guard verified else { return "Couldn’t verify the bundled StudioMCP helper. Rebuild or reinstall the app." }
            if current == .moved {
                guard action == .repair, let previous else { return "The app moved. Choose Repair to update the path." }
                try await run(removal(client))
                do { try await run(registration(client)) }
                catch {
                    if (try? await inspect(client, binary: binary, previous: previous)) == .absent {
                        try? await run(registration(client, path: previous))
                    }
                    throw error
                }
            } else if current == .absent { try await run(registration(client)) }
            guard try await inspect(client, binary: binary, previous: previous) == .same else { throw Issue.unsuccessful }
            UserDefaults.standard.set(helper.path, forKey: key)
            return "Registered with \(client.name). Restart the client and ask what’s connected in the studio."
        } catch Issue.conflict {
            return "A different or customised \(server) entry already exists. Review it in \(client.name) before continuing."
        } catch {
            return "Couldn’t verify setup. Check the \(client.name) installation and its MCP settings, or copy the command."
        }
    }
}
