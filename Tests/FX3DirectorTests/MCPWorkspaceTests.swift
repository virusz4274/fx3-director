import Foundation
import AppKit
import Testing
@testable import FX3Director

@MainActor struct MCPWorkspaceTests {
    private let first = UUID(), second = UUID()
    private let workspace: MCPWorkspace

    init() {
        let frames = FrameStore(), camera = Camera(frames: frames, simulatedOnly: true)
        let director = Director(camera: camera, frames: frames)
        let reader = PrompterSession(director: director, directory: nil)
        workspace = MCPWorkspace(director: director, reader: reader)
    }

    private func call(_ tool: String, _ args: AIJSON = [:], from client: UUID? = nil,
                      label: String = "codex", image: Bool = false) async throws -> AIJSON {
        let message: AIJSON = ["label": label, "tool": tool, "arguments": args]
        let bytes = try JSONSerialization.data(withJSONObject: message)
        let reply = await workspace.receive(client ?? first, data: bytes)
        let json = try #require(try JSONSerialization.jsonObject(with: reply) as? AIJSON)
        if image {
            let encoded = try #require(json["jpeg"] as? String)
            let data = try #require(Data(base64Encoded: encoded))
            #expect(NSImage(data: data) != nil)
        } else { #expect(json["jpeg"] == nil) }
        return try #require(json["result"] as? AIJSON)
    }

    private func approve(_ id: UUID) async throws -> MCPConnection {
        let pending = try await call("get_studio_status", from: id)
        let client = try #require(workspace.clients.first { $0.id == id })
        #expect(pending["code"] as? String == "approval_required")
        #expect((pending["message"] as? String)?.contains(client.code) == true)
        #expect(pending["camera"] == nil && pending["snapshotRef"] == nil)
        workspace.approve(client)
        return client
    }

    @Test func healthAndUnknownRequestsCannotReadTheStudio() async throws {
        #expect(!workspace.running)
        let health = try await call("_health")
        #expect(health["healthy"] as? Bool == true && workspace.clients.isEmpty)
        for tool in ["record", "get_script", "set_light", "approve", "read_file"] {
            let result = try await call(tool)
            #expect(result["code"] as? String == "invalid_arguments")
        }
        #expect(workspace.clients.isEmpty && !workspace.reader.active)
    }

    @Test func statusAndRevocationStayOnOneConnection() async throws {
        let client = try await approve(first)
        let d = workspace.director
        d.obs.state = .ready
        d.obs.recording = true
        workspace.reader.draft = "private-dialogue"
        d.brief = "private-project"
        let status = try await call("get_studio_status")
        #expect(status["mode"] as? String == "simulated")
        #expect(status["destination"] as? String == "obs")
        #expect((status["obs"] as? AIJSON)?["recording"] as? String == "recording")
        #expect((status["camera"] as? AIJSON)?["recording"] as? String == "unknown")
        #expect(status["adjustmentsLocked"] as? Bool == true)
        #expect(!String(describing: status).contains("private-"))
        let snapshot = try #require(status["snapshotRef"] as? String)
        let labelChanged = try await call("get_camera_settings", label: "claude")
        #expect(labelChanged["code"] as? String == "permission_denied")
        let other = try await approve(second)
        let result = try await call("get_lights", ["snapshotRef": snapshot], from: second)
        #expect(result["code"] as? String == "stale_snapshot")
        #expect(client.code != other.code && workspace.approvedCount == 2)
        workspace.revoke(client)
        #expect(workspace.approvedCount == 1 && other.approved && !client.approved)
        let retry = try await call("get_lights")
        #expect(retry["code"] as? String == "approval_required")
        workspace.expire(now: .now + .seconds(100))
        #expect(workspace.clients.count == 1)
        workspace.revokeAll()
        #expect(workspace.clients.isEmpty)
    }

    @Test func draftRequiresReviewAndCannotOverwriteLaterEdits() async throws {
        let client = try await approve(first)
        let reader = workspace.reader
        reader.draft = "Saved locally"
        let args: AIJSON = ["requestId": "draft-1", "text": "A new line"]
        let result = try await call("stage_prompter_draft", args)
        let id = try #require(result["id"] as? String)
        #expect(reader.draft == "Saved locally")
        let duplicate = try await call("stage_prompter_draft", args)
        #expect(duplicate["id"] as? String == id)
        let collision = try await call("stage_prompter_draft", ["requestId": "draft-1", "text": "Different"])
        #expect(collision["code"] as? String == "duplicate_request")
        reader.draft = "Manual edit"
        await workspace.accept(client, id: id)
        #expect(reader.draft == "Manual edit")
        let stale = try await call("get_operation_status", ["id": id])
        #expect(stale["status"] as? String == "stale_snapshot")
        let next = try await call("stage_prompter_draft", ["requestId": "draft-2", "text": "Next draft"])
        await workspace.accept(client, id: id)
        #expect(reader.draft == "Manual edit")
        let nextID = try #require(next["id"] as? String)
        await workspace.accept(client, id: nextID)
        #expect(reader.draft == "Next draft" && reader.useDraft == true)
        #expect(!reader.active && !reader.speech.active && workspace.director.script == nil)
        _ = try await approve(second)
        let foreign = try await call("get_operation_status", ["id": nextID], from: second)
        #expect(foreign["code"] as? String == "unknown_operation")
        reader.choose(.window)
        reader.start()
        defer { reader.end() }
        let blocked = try await call("stage_prompter_draft", ["requestId": "draft-3", "text": "Another draft"])
        #expect(blocked["code"] as? String == "busy")
    }

    @Test func snapshotAndPendingActionsExpire() async throws {
        let client = try await approve(first)
        let status = try await call("get_studio_status")
        let snapshot = try #require(status["snapshotRef"] as? String)
        workspace.director.countdown = 3
        let stale = try await call("get_camera_settings", ["snapshotRef": snapshot])
        #expect(stale["code"] as? String == "stale_snapshot")
        let args: AIJSON = ["requestId": "draft", "text": "Another draft"]
        let blocked = try await call("stage_prompter_draft", args)
        #expect(blocked["code"] as? String == "busy")
        workspace.director.countdown = nil
        let pending = try await call("stage_prompter_draft", args)
        let id = try #require(pending["id"] as? String)
        workspace.expire(now: .now + .seconds(120))
        await workspace.accept(client, id: id)
        let expired = try await call("get_operation_status", ["id": id])
        #expect(expired["status"] as? String == "expired" && workspace.reader.draft.isEmpty)
    }

    @Test func sceneSharingIsExplicitAndInvalidatedOnEdit() async throws {
        let client = try await approve(first)
        let d = workspace.director
        let scene = try d.sceneLibrary.save(recipe: d.currentRecipe(name: "Confidential setup"), includesGrade: true)
        let before = try await call("get_studio_status")
        #expect(before["sceneRef"] == nil)
        workspace.share(scene, with: client)
        let shared = try await call("get_studio_status")
        let ref = try #require(shared["sceneRef"] as? String)
        let diff = try await call("compare_scene", ["sceneRef": ref])
        #expect(diff["differences"] != nil && !String(describing: diff).contains("Confidential"))
        _ = try d.sceneLibrary.save(id: scene.id, recipe: d.currentRecipe(name: "Updated"), includesGrade: true)
        let after = try await call("compare_scene", ["sceneRef": ref])
        #expect(after["code"] as? String == "permission_denied" && client.scene == nil)
    }

    @Test func oneImagePerApprovalAndNoReuseAcrossSources() async throws {
        let client = try await approve(first)
        let frames = workspace.director.frames
        let context = try #require(CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let frame = try #require(context.makeImage())
        frames.push(frame)
        let blocked = try await call("get_preview_frame")
        #expect(blocked["code"] as? String == "approval_required")
        let denied = try await call("get_frame_stats")
        #expect(denied["code"] as? String == "permission_denied")
        client.stats = true
        let stats = try await call("get_frame_stats")
        #expect(stats["meanLuma"] != nil)
        workspace.allowStill(client)
        _ = try await call("get_preview_frame", image: true)
        let repeated = try await call("get_preview_frame")
        #expect(repeated["code"] as? String == "approval_required")
        workspace.allowStill(client)
        frames.push(frame, source: .usb(UUID()))
        let switched = try await call("get_preview_frame")
        #expect(switched["code"] as? String == "preview_unavailable")
    }

    @Test func registrationHandlesSpacesAndRejectsConflicts() throws {
        let path = "/Library/Creator's Studio/FX3 Director.app/Contents/Helpers/StudioMCP"
        let setup = MCPSetup(demo: true, helper: URL(fileURLWithPath: path))
        let json = try #require(try JSONSerialization.jsonObject(with: Data(setup.genericConfig.utf8)) as? AIJSON)
        let entries = try #require(json["mcpServers"] as? AIJSON)
        #expect((entries[setup.server] as? AIJSON)?["command"] as? String == path)
        let entry: AIJSON = ["type": "stdio", "command": path, "args": ["--demo", "--label", "codex"]]
        #expect(setup.state(entry, client: .codex, previous: nil) == .same)
        #expect(setup.state(entry, client: .claude, previous: nil) == .conflict)
        let custom = entry.merging(["env": ["KEY": "private"]]) { _, new in new }
        #expect(setup.state(custom, client: .codex, previous: path) == .conflict)
        let moved = MCPSetup(demo: true, helper: URL(fileURLWithPath: "/other"))
        #expect(moved.state(entry, client: .codex, previous: nil) == .conflict)
        #expect(moved.state(entry, client: .codex, previous: path) == .moved)
        #expect(setup.registration(.claude).contains(path) && setup.server == "fx3-studio-demo")
        #expect(setup.command(.codex).contains("'\\''"))
    }
}
