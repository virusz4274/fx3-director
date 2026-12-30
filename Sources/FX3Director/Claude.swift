import AppKit
import Foundation
import StudioCore

/// The CLI owns authentication and inference. Only model enumeration uses the optional SDK bridge.
struct ClaudeProvider: AIProvider {
    let id = "claude", label = "Claude Code"

    private func scope(_ binary: URL) async throws -> String {
        let version = try await AIRuntime.version(binary, marker: "Claude Code")
        let data = try await AIRuntime.run(binary, ["auth", "status"], seconds: 10) { try $0.readAll() }
        guard let account = try? JSONSerialization.jsonObject(with: data) as? AIJSON,
              account["loggedIn"] as? Bool == true else { throw AIError.signedOut }
        let identity = account.filter { ["email", "authMethod", "orgId", "apiProvider", "configDirectory"].contains($0.key) }
        return try AIRuntime.scope(binary, version, identity)
    }

    func discover() async throws -> AIModelCatalog {
        let binary = try AIRuntime.binary(id)
        let scope = try await scope(binary)
        let help = try await AIRuntime.run(binary, ["--help"], seconds: 10) { try $0.readAll() }
        let options = String(decoding: help, as: UTF8.self)
        guard ["--safe-mode", "--tools", "--no-session-persistence", "--json-schema", "--strict-mcp-config",
               "--disable-slash-commands", "--input-format", "--output-format"].allSatisfy({ options.contains($0) })
        else { throw AIError.unsafeRuntime }
        let bridge = UserDefaults.standard.string(forKey: "advisor.claude.bridge") ??
            NSHomeDirectory() + "/Library/Application Support/FX3 Director/AI/claude-catalog.mjs"
        if bridge.hasPrefix("/"), FileManager.default.isReadableFile(atPath: bridge),
           let node = try? AIRuntime.binary("node") {
            do {
                let data = try await AIRuntime.run(node, [bridge, binary.path], seconds: 20) { try $0.readAll() }
                return try Self.catalog(data, scope: scope)
            } catch is CancellationError { throw CancellationError() }
            catch { /* A missing SDK or incompatible bridge leaves CLI default available. */ }
        }
        return try Self.catalog(nil, scope: scope)
    }

    static func catalog(_ data: Data?, scope: String) throws -> AIModelCatalog {
        var models = [AIModel]()
        if let data {
            guard let response = try JSONSerialization.jsonObject(with: data) as? AIJSON,
                  response["version"] as? Int == 1, let rows = response["models"] as? [AIJSON],
                  !rows.isEmpty else { throw AIError.catalog }
            for row in rows {
                guard let value = row["value"] as? String, let name = row["displayName"] as? String else { throw AIError.catalog }
                let efforts = row["supportsEffort"] as? Bool == true ? row["supportedEffortLevels"] as? [String] ?? [] : []
                models.append(AIModel(id: value, invocation: value == "default" ? nil : value,
                                      label: name, resolved: row["resolvedModel"] as? String,
                                      isDefault: value == "default", efforts: efforts, imageLimit: 3))
            }
        }
        if !models.contains(where: \.isDefault) {
            // Omitting --model asks this installation for its configured default.
            models.append(AIModel(id: "default", invocation: nil, label: "CLI default", isDefault: true, imageLimit: 3))
        }
        return try AIModelCatalog(provider: "claude", scope: scope, models: models, defaultOnly: data == nil)
    }

    func answer(_ query: AIQuery) async throws -> AIReply {
        let binary = try AIRuntime.binary(id)
        guard try await scope(binary) == query.job.scope else { throw AIError.accountChanged }
        return try await AIRuntime.run(binary, Self.arguments(query), seconds: 150) { pipe in
            try Self.exchange(query, stream: pipe)
        }
    }

    static func arguments(_ query: AIQuery) -> [String] {
        var args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                    "--json-schema", query.schema, "--tools", "", "--safe-mode", "--strict-mcp-config",
                    "--no-session-persistence", "--permission-mode", "dontAsk", "--disable-slash-commands",
                    "--system-prompt", "Follow the supplied studio instructions. Return only the requested JSON."]
        if let model = query.job.reportedModel ?? query.job.model.invocation { args += ["--model", model] }
        if let effort = query.job.selection.effort { args += ["--effort", effort] }
        return args
    }

    static func exchange(_ query: AIQuery, stream: AIStream) throws -> AIReply {
        // Send user context through stdin. Keep brief, notes and images out of process listings.
        var content = query.images.map { bytes -> AIJSON in
            ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": bytes.base64EncodedString()]]
        }
        content.append(["type": "text", "text": query.system + "\n\n" + query.text])
        try stream.send(["type": "user", "message": ["role": "user", "content": content]])
        stream.endInput()
        var reported: String?
        func observe(_ name: String?) throws {
            guard let name, !name.isEmpty else { return }
            if let expected = reported ?? query.job.reportedModel ?? query.job.model.resolved,
               name != expected { throw AIError.rerouted }
            reported = name
        }
        while true {
            let row = try stream.next()
            switch row["type"] as? String {
            case "system":
                if row["subtype"] as? String == "init" {
                    let tools = row["tools"] as? [String] ?? []
                    guard tools.allSatisfy({ $0 == "StructuredOutput" }),
                          (row["mcp_servers"] as? [AIJSON] ?? []).isEmpty else { throw AIError.unsafeRuntime }
                    try observe(row["model"] as? String)
                }
            case "assistant":
                guard let message = row["message"] as? AIJSON else { throw AIError.protocolFailure }
                try observe(message["model"] as? String)
                for block in message["content"] as? [AIJSON] ?? [] {
                    if block["type"] as? String == "tool_use", block["name"] as? String != "StructuredOutput" {
                        throw AIError.unsafeRuntime
                    }
                }
            case "control_request", "tool_progress": throw AIError.unsafeRuntime
            case "rate_limit_event":
                if (row["rate_limit_info"] as? AIJSON)?["status"] as? String == "rejected" { throw AIError.quota }
            case "result":
                guard row["is_error"] as? Bool != true, row["subtype"] as? String == "success",
                      let object = row["structured_output"] as? AIJSON else { throw AIError.request }
                if let names = (row["modelUsage"] as? AIJSON)?.keys {
                    for name in names { try observe(name) }
                }
                let usage = row["usage"] as? AIJSON
                let tokens = (usage?["input_tokens"] as? Int).map { $0 + (usage?["output_tokens"] as? Int ?? 0) }
                return AIReply(answer: try JSONSerialization.data(withJSONObject: object), model: reported, tokens: tokens)
            default: continue
            }
        }
    }
}

enum Claude {
    static func jpeg(_ img: CGImage, width: CGFloat = 1280) -> Data? {
        let k = min(1, width / CGFloat(img.width)), w = Int(CGFloat(img.width) * k), h = Int(CGFloat(img.height) * k)
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        c.interpolationQuality = .high
        c.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return c.makeImage().flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .jpeg, properties: [.compressionFactor: 0.8]) }
    }

    static var binary: String? {
        let h = NSHomeDirectory()
        return ["\(h)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude", "\(h)/.claude/local/claude"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// One question to Claude through the Claude Code login on this Mac, answered as JSON in the given shape.
    static func ask<T: Decodable>(_ type: T.Type, system: String, text: String, images: [CGImage] = [], schema: String,
                                  model: String, effort: String) async throws -> T {
        guard let bin = binary else { throw CameraError("Claude Code isn't installed on this Mac.") }
        var content: [[String: Any]] = images.compactMap { jpeg($0) }.map {
            ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": $0.base64EncodedString()]]
        }
        content.append(["type": "text", "text": text])
        let line = try JSONSerialization.data(withJSONObject: ["type": "user", "message": ["role": "user", "content": content]]) + Data("\n".utf8)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        // No tools, plugins or saved history: it can only look and answer.
        p.arguments = ["-p", "--model", model, "--effort", effort, "--input-format", "stream-json", "--output-format", "stream-json",
                       "--verbose", "--json-schema", schema, "--tools", "", "--safe-mode", "--strict-mcp-config",
                       "--no-session-persistence", "--system-prompt", system]
        p.currentDirectoryURL = FileManager.default.temporaryDirectory
        var env = ProcessInfo.processInfo.environment
        env["CLAUDECODE"] = nil
        env["PATH"] = "\(NSHomeDirectory())/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        p.environment = env
        let i = Pipe(), o = Pipe()
        p.standardInput = i; p.standardOutput = o; p.standardError = FileHandle.nullDevice

        let out: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                DispatchQueue.global().async {
                    do { try p.run() } catch { return c.resume(throwing: error) }
                    let kill = DispatchWorkItem { if p.isRunning { p.terminate() } }
                    DispatchQueue.global().asyncAfter(deadline: .now() + 150, execute: kill)
                    DispatchQueue.global().async { try? i.fileHandleForWriting.write(contentsOf: line); try? i.fileHandleForWriting.close() }
                    let d = o.fileHandleForReading.readDataToEndOfFile()
                    p.waitUntilExit(); kill.cancel()
                    c.resume(returning: d)
                }
            }
        } onCancel: { if p.isRunning { p.terminate() } }
        try Task.checkCancellation()

        for l in out.split(separator: UInt8(ascii: "\n")).reversed() {
            guard let j = try? JSONSerialization.jsonObject(with: Data(l)) as? [String: Any], j["type"] as? String == "result" else { continue }
            if let s = j["structured_output"] { return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: s)) }
            throw CameraError("Claude couldn't answer: \((j["result"] as? String)?.prefix(200) ?? "no details given")")
        }
        throw CameraError("Claude didn't answer. Open Terminal, run claude, and check you're signed in.")
    }
}
