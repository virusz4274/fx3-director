import Foundation
import Testing
@testable import FX3Director

@MainActor struct GemmaRuntimeTests {
    @Test func missingHelperCannotAnswer() async {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let runtime = GemmaRuntime(executable: missing)
        do {
            try await runtime.prepare(modelURL: missing)
            Issue.record("An unavailable helper reported ready")
        } catch {}
        runtime.stop()
        do {
            _ = try await runtime.answer(system: "One digit", user: "Example")
            Issue.record("A stopped helper produced an answer")
        } catch {}
    }

    @Test func stoppingAnUnreadyHelperInvalidatesItsLaunch() async throws {
        // Simulate slow model loading without opening a listener or accessing a model.
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }
        let helper = directory.appendingPathComponent("Stub")
        let arguments = directory.appendingPathComponent("Model path")
        let stub = """
        #!/bin/sh
        printf '%s\\n' "$@" > "$5"
        exec /bin/sleep 30
        """
        try stub.write(to: helper, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let runtime = GemmaRuntime(executable: helper)
        defer { runtime.stop() }
        let startup = Task { try await runtime.prepare(modelURL: arguments) }
        let deadline = ContinuousClock.now + .seconds(3)
        var flags = [String]()
        while flags.count < 5 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            let text = try? String(contentsOf: arguments, encoding: .utf8)
            flags = text?.split(separator: "\n").map(String.init) ?? []
        }
        try #require(flags.count >= 5 && flags.first == "--host")
        #expect(flags.contains("--offline"))
        #expect(flags.contains("--no-webui"))
        #expect(flags.contains(arguments.path))
        #expect(flags[1].hasSuffix(".sock"))
        let folder = URL(fileURLWithPath: flags[1]).deletingLastPathComponent()
        let attributes = try files.attributesOfItem(atPath: folder.path)
        #expect(attributes[.posixPermissions] as? Int == 0o700)
        runtime.stop()
        do {
            try await startup.value
            Issue.record("A stale helper became ready after stop")
        } catch is CancellationError {}
        #expect(!files.fileExists(atPath: folder.path))
    }
}
