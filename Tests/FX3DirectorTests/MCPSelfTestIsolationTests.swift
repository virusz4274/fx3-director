import Foundation
import StudioBridge
import Testing
@testable import FX3Director

@Suite @MainActor struct MCPSelfTestIsolationTests {
    @Test func bothExplicitLaunchesUseOneEndpointWithoutChangingRegistrations() throws {
        let endpoint = try StudioSelfTestEndpoint.create()
        defer { _ = endpoint.removeDirectoryIfEmpty() }
        let helper = URL(fileURLWithPath: "/example/FX3 Director.app/Contents/Helpers/StudioMCP")
        let demo = MCPSetup(demo: true, helper: helper)
        let live = MCPSetup(demo: false, helper: helper)

        #expect(try demo.selfTestArgs(endpoint) ==
                ["--demo", "--self-test-socket", endpoint.socketPath, "--check"])
        #expect(try demo.selfTestArgs(endpoint, client: .codex) ==
                ["--demo", "--self-test-socket", endpoint.socketPath, "--label", "codex"])
        #expect(throws: MCPSetup.Issue.self) { try live.selfTestArgs(endpoint) }
        #expect(throws: MCPSetup.Issue.self) { try live.selfTestArgs(endpoint, client: .codex) }

        #expect(demo.options == ["--demo"] && live.options.isEmpty)
        #expect(demo.args(.codex) == ["--demo", "--label", "codex"])
        #expect(live.args(.claude) == ["--label", "claude"])
        #expect(demo.registration(.codex) ==
                ["mcp", "add", "fx3-studio-demo", "--", helper.path, "--demo", "--label", "codex"])
        #expect(live.registration(.claude) ==
                ["mcp", "add", "--transport", "stdio", "--scope", "user", "fx3-studio", "--", helper.path,
                 "--label", "claude"])
        #expect(!demo.genericConfig.contains("--self-test-socket"))
        #expect(!live.genericConfig.contains(endpoint.socketPath))
    }

    @Test func testHelperGetsOnlyPrivateEnvironmentAndExitsBeforeCleanup() async throws {
        let endpoint = try StudioSelfTestEndpoint.create()
        let server = StudioSocketServer(testEndpoint: endpoint)
        defer { server.stop(); _ = endpoint.removeDirectoryIfEmpty() }
        try server.start(demo: true, onRequest: { _, data in data }, onDisconnect: { _ in })
        let (status, output) = try await MCPSelfTestRunner.run(URL(fileURLWithPath: "/usr/bin/env"), [],
                                                               endpoint: endpoint, seconds: 6) {
            try $0.readExit()
        }
        #expect(status == 0)
        let entries = String(decoding: output, as: UTF8.self).split(separator: "\n").map(String.init)
        #expect(Set(entries) == ["PATH=/usr/bin:/bin", "HOME=\(endpoint.directoryPath)",
                                "CFFIXED_USER_HOME=\(endpoint.directoryPath)", "TMPDIR=\(endpoint.directoryPath)"])
        server.stop()
        #expect(endpoint.removeDirectoryIfEmpty())
    }
}
