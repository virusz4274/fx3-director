import Foundation
import StudioCore
import Testing
@testable import FX3Director

private final class RecordingStream: AIStream {
    var sent = [AIJSON]()
    var queue: [AIJSON]
    var closed = false
    init(_ queue: [AIJSON]) { self.queue = queue }
    func send(_ object: AIJSON) throws { sent.append(object) }
    func next() throws -> AIJSON {
        guard !queue.isEmpty else { throw AIError.timeout }
        return queue.removeFirst()
    }
    func endInput() { closed = true }
}

private func response(_ id: Int, _ object: AIJSON) -> AIJSON { ["id": id, "result": object] }

@Test func codexDiscoveryHasNoThreadOrContent() throws {
    let setup = [response(1, [:]), response(2, ["account": ["type": "apiKey"]])]
    let model: AIJSON = ["id": "unique", "displayName": "Common", "model": "invoke", "isDefault": true,
                         "inputModalities": ["text", "image"], "supportedReasoningEfforts": [["reasoningEffort": "new"]]]
    let first = response(3, ["data": [model], "nextCursor": "more"])
    let last = response(4, ["data": [["id": "two", "displayName": "Common", "model": "other"]]])
    let stream = RecordingStream(setup + [first, last])
    let session = CodexSession(stream)
    _ = try session.connect()
    let models = try session.models()
    #expect(models.map(\.id) == ["unique", "two"])
    #expect(models.first?.efforts == ["new"])
    #expect(models.first?.invocation == "invoke")
    #expect(models.last?.imageLimit == 0)
    #expect(stream.sent.compactMap { $0["method"] as? String } == ["initialize", "initialized", "account/read", "model/list", "model/list"])
    let request = stream.sent.last?["params"] as? AIJSON
    #expect(request?["cursor"] as? String == "more")
    #expect(request?["includeHidden"] as? Bool == false)
    let cycle = CodexSession(RecordingStream(setup + [first, response(4, ["data": [], "nextCursor": "more"])]))
    _ = try cycle.connect()
    #expect(throws: AIError.catalog) { try cycle.models() }
    #expect(throws: AIError.signedOut) { try CodexSession(RecordingStream([setup[0], response(2, [:])])).connect() }
}

@Test func codexChecksActualServerAndToolConfiguration() throws {
    var flags = Dictionary(uniqueKeysWithValues: CodexProvider.disabledFeatures.map { ($0, false) })
    func session() -> CodexSession {
        let config: AIJSON = ["features": flags, "web_search": "disabled", "model_provider": "openai",
                              "mcp_servers": ["active": ["enabled": true], "unused": ["enabled": false]]]
        return CodexSession(RecordingStream([response(1, ["config": config])]))
    }
    #expect(try session().enabledServers() == ["active"])
    #expect(CodexProvider.arguments(disabling: ["active"]).contains("mcp_servers.active.enabled=false"))
    flags["shell_tool"] = true
    #expect(throws: AIError.unsafeRuntime) { try session().enabledServers() }
}

@Test func claudePreservesAliasesAndFallsBackOnlyToExplicitDefault() throws {
    let fixture = #"{"version":1,"models":[{"value":"next","displayName":"Demo","resolvedModel":"v12","supportsEffort":true,"supportedEffortLevels":["future"]}]}"#
    let catalog = try ClaudeProvider.catalog(Data(fixture.utf8), scope: "a")
    let model = try catalog.resolve(.init(provider: "claude", modelID: "next", effort: "future"))
    #expect(model.invocation == "next")
    #expect(model.resolved == "v12")
    let fallback = try ClaudeProvider.catalog(nil, scope: "a")
    #expect(fallback.defaultOnly)
    #expect(try fallback.resolve(.init(provider: "claude")).invocation == nil)
    #expect(throws: AIError.retired) { try fallback.resolve(.init(provider: "claude", modelID: "next")) }
}

private func request(_ task: AdvisorTask, provider: String) throws -> AIQuery {
    let model = AIModel(id: "label", invocation: "exact", label: "Demo", resolved: "exact", isDefault: true,
                        efforts: ["next"], imageLimit: 3)
    let catalog = try AIModelCatalog(provider: provider, scope: "a", models: [model])
    let job = try AIJob(selection: .init(provider: provider, effort: "next"), catalog: catalog)
    let frames = (0..<(task == .script ? 0 : task.images.upperBound)).map { Data([UInt8($0)]) }
    return AIQuery(job: job, task: task, system: "instructions", text: "private", images: frames, schema: #"{"type":"object"}"#)
}

private let thread = response(1, ["thread": ["id": "t", "ephemeral": true] as AIJSON, "modelProvider": "openai",
                                  "model": "exact", "approvalPolicy": "never", "sandbox": ["type": "readOnly"]])
private let turn = response(2, ["turn": ["id": "x"]])
private func event(_ method: String, _ params: AIJSON = [:]) -> AIJSON {
    ["method": method, "params": ["threadId": "t", "turnId": "x"].merging(params) { _, new in new }]
}

@Test func replayEveryTaskWithOrderedImages() throws {
    for task in AdvisorTask.allCases {
        let answer = try AdvisorOutput.demo(task, text: "")
        let object = try JSONSerialization.jsonObject(with: answer) as! AIJSON
        let query = try request(task, provider: "codex")
        let final = ["type": "agentMessage", "phase": "final_answer", "text": String(decoding: answer, as: UTF8.self)]
        let stream = RecordingStream([thread, turn, event("item/completed", ["turnId": "old", "item": final]),
                                      event("item/completed", ["item": final]),
                                      event("turn/completed", ["turn": ["id": "x", "status": "completed"]])])
        let reply = try CodexSession(stream).answer(query)
        #expect(reply.answer == answer)
        #expect(reply.model == "exact")
        let params = stream.sent.last?["params"] as? AIJSON
        #expect(params?["effort"] as? String == "next")
        #expect(params?["model"] as? String == "exact")
        let content = params?["input"] as? [AIJSON] ?? []
        #expect(content.compactMap { $0["url"] as? String } == query.images.map { "data:image/jpeg;base64," + $0.base64EncodedString() })
        let other = try request(task, provider: "claude")
        let cli = RecordingStream([["type": "system", "subtype": "init", "model": "exact"],
                                   ["type": "result", "subtype": "success", "structured_output": object]])
        let args = ClaudeProvider.arguments(other)
        #expect(args.contains("next") && args.contains("exact") && args.contains("--strict-mcp-config"))
        #expect(!args.contains("private"))
        let result = try ClaudeProvider.exchange(other, stream: cli)
        #expect(result.model == "exact")
        #expect(try JSONSerialization.jsonObject(with: result.answer) as? NSDictionary == object as NSDictionary)
        #expect(cli.closed)
        let message = cli.sent.first?["message"] as? AIJSON
        let blocks = message?["content"] as? [AIJSON] ?? []
        let actual = blocks.compactMap { ($0["source"] as? AIJSON)?["data"] as? String }
        #expect(actual == other.images.map { $0.base64EncodedString() })
    }
}

@Test func toolOrModelChangesNeverYieldAdvice() throws {
    let query = try request(.look, provider: "codex")
    func replay(_ row: AIJSON) throws -> AIReply {
        try CodexSession(RecordingStream([thread, turn, row])).answer(query)
    }
    #expect(throws: AIError.rerouted) { try replay(event("model/rerouted")) }
    #expect(throws: AIError.unsafeRuntime) { try replay(["method": "approval", "id": 3]) }
    #expect(throws: AIError.unsafeRuntime) { try replay(event("item/started", ["item": ["type": "commandExecution"]])) }
    #expect(throws: AIError.timeout) { try replay(event("item/completed", ["item": ["type": "agentMessage", "phase": "commentary"]])) }
    let claude = try request(.drift, provider: "claude")
    #expect(throws: AIError.rerouted) {
        try ClaudeProvider.exchange(claude, stream: RecordingStream([["type": "system", "subtype": "init", "model": "other"]]))
    }
    #expect(throws: AIError.unsafeRuntime) {
        try ClaudeProvider.exchange(claude, stream: RecordingStream([["type": "control_request"]]))
    }
}

@Test func advisorySchemaRejectsUnexpectedChangesAndWrongTypes() throws {
    struct Advice: Decodable { let note: String }
    let schema = #"{"type":"object","additionalProperties":false,"required":["note"],"properties":{"note":{"type":"string"},"gain":{"type":["number","null"],"maximum":2}}}"#
    for raw in [#"{"note":"test","changes":[]}"#, #"{"note":"test","gain":true}"#, #"{"note":"test","gain":5}"#, "invalid", "{}"] {
        #expect(throws: AIError.invalidAnswer) { try AdvisorOutput.decode(Advice.self, data: Data(raw.utf8), schema: schema) }
    }
    let accepted = try AdvisorOutput.decode(Advice.self, data: Data(#"{"note":"ok","gain":null}"#.utf8), schema: schema)
    #expect(accepted.note == "ok")
}
