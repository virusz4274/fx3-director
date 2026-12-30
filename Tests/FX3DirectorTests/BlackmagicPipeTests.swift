import Foundation
import Testing
@testable import FX3Director

/// These small, temporary scripts use only the standard library from the Mac
/// developer tools. They never import a camera helper or open a network socket.
struct BlackmagicPipeTests {
    private func fixture(_ body: String, run: (BlackmagicPipe, URL) async throws -> Void) async throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        let script = folder.appendingPathComponent("fixture.py")
        try ("import os, sys\n" + body).write(to: script, atomically: true, encoding: .utf8)
        let pipe = BlackmagicPipe(python: URL(fileURLWithPath: "/usr/bin/python3"), script: script)
        do { try await run(pipe, script) }
        catch {
            try? await pipe.finish()
            throw error
        }
        try await pipe.finish()
    }

    @Test func isolatedProcessHandlesMultipleExchangesAndClosesOnEOF() async throws {
        try await fixture(#"""
        assert len(sys.argv) == 1 and sys.flags.isolated and sys.dont_write_bytecode
        assert 'PYTHONPATH' not in os.environ and os.environ.get('NO_PROXY') == '*'
        for line in sys.stdin.buffer:
            sys.stdout.buffer.write(line)
        open(__file__ + '.closed', 'wb').close()
        """#) { pipe, script in
            let small = Data(#"{"action":"frame"}"#.utf8)
            var large = Data(#"{"frame":""#.utf8)
            large.append(Data(repeating: 65, count: 4 * 1024 * 1024 - large.count - 2))
            large.append(contentsOf: #""}"#.utf8)
            async let first = pipe.exchange(small, timeout: .seconds(10))
            async let second = pipe.exchange(large, timeout: .seconds(10))
            let (one, two) = try await (first, second)
            #expect(one == small)
            #expect(two == large)
            try await pipe.finish()
            #expect(FileManager.default.fileExists(atPath: script.path + ".closed"))
            await #expect(throws: BlackmagicPipeError.closed) {
                try await pipe.exchange(small, timeout: .seconds(1))
            }
        }
    }

    @Test(arguments: [
        #"sys.stdout.write('{"partial":"private"}')"#,
        #"os.write(1, b'{}\n{}\n')"#,
        #"sys.stdout.write('\n')"#,
        #"sys.stdout.write('x' * (4 * 1024 * 1024 + 1) + '\n')"#
    ])
    func badFrameEndsSession(_ output: String) async throws {
        try await fixture("sys.stdin.readline()\n" + output) { pipe, _ in
            let request = Data("{}".utf8)
            await #expect(throws: BlackmagicPipeError.framing) {
                try await pipe.exchange(request, timeout: .seconds(8))
            }
            await #expect(throws: BlackmagicPipeError.closed) {
                try await pipe.exchange(request, timeout: .seconds(1))
            }
        }
    }

    @Test func timeoutCannotReuseAStaleReply() async throws {
        try await fixture(#"""
        sys.stdin.readline()
        sys.stderr.write("private")
        sys.stdin.readline()
        """#) { pipe, _ in
            let request = Data("{}".utf8)
            await #expect(throws: BlackmagicPipeError.timeout) {
                try await pipe.exchange(request, timeout: .milliseconds(120))
            }
            await #expect(throws: BlackmagicPipeError.closed) {
                try await pipe.exchange(request, timeout: .seconds(1))
            }
        }
    }

    @Test func rejectsEmbeddedCommandsAndHidesLaunchDetails() async throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let invalid = BlackmagicPipe(python: missing, script: missing)
        await #expect(throws: BlackmagicPipeError.framing) {
            try await invalid.exchange(Data("{}\n{}".utf8), timeout: .seconds(1))
        }
        let broken = BlackmagicPipe(python: missing, script: missing)
        await #expect(throws: BlackmagicPipeError.unavailable) {
            try await broken.exchange(Data("{}".utf8), timeout: .seconds(1))
        }
        try await broken.finish()
    }
}
