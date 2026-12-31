import Darwin
import Foundation
import Testing
@testable import StudioBridge

/// Exercise real AF_UNIX streams with two ends in this signed process. Every
/// test gets its own private directory, unrelated to either studio socket.
@Suite @MainActor struct LocalSocketTests {
    private final class Fixture {
        let directory = "/private/tmp/FX3 socket \(UUID().uuidString)"
        var endpoint: StudioEndpoint {
            StudioEndpoint(directory: directory, expectedExecutable: Bundle.main.executableURL!.resolvingSymlinksInPath())
        }
        var other: StudioEndpoint {
            StudioEndpoint(directory: directory, expectedExecutable: URL(fileURLWithPath: "/usr/bin/true"))
        }

        deinit { try? FileManager.default.removeItem(atPath: directory) }

        func send(_ client: StudioSocketClient, _ data: Data = Data([42])) async throws -> Data {
            try await Task.detached { try client.request(data) }.value
        }

        func raw(bind: Bool = false, demo: Bool = true) throws -> Int32 {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw StudioSocketError.unavailable }
            var address = sockaddr_un()
            let length = MemoryLayout<sockaddr_un>.size
            address.sun_len = UInt8(length)
            address.sun_family = sa_family_t(AF_UNIX)
            let path = endpoint.path(demo: demo)
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
            let result = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind ? Darwin.bind(fd, $0, socklen_t(length)) : Darwin.connect(fd, $0, socklen_t(length))
                }
            }
            guard result == 0 else { close(fd); throw StudioSocketError.unavailable }
            return fd
        }
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() && .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition())
    }

    @Test func privateSingleOwnerAndSeparateModes() async throws {
        let rig = Fixture()
        let server = StudioSocketServer(endpoint: rig.endpoint)
        let other = StudioSocketServer(endpoint: rig.endpoint)
        defer { server.stop(); other.stop() }
        let demo = StudioSocketClient(demo: true, endpoint: rig.endpoint)
        let live = StudioSocketClient(demo: false, endpoint: rig.endpoint)
        defer { demo.close(); live.close() }
        await #expect(throws: StudioSocketError.unavailable) { try await rig.send(demo) }
        try server.start(demo: true, onRequest: { _, data in data }, onDisconnect: { _ in })
        var info = stat()
        #expect(lstat(rig.directory, &info) == 0)
        #expect(info.st_mode == S_IFDIR | 0o700)
        #expect(lstat(rig.endpoint.path(demo: true), &info) == 0)
        #expect(info.st_mode == S_IFSOCK | 0o600)
        #expect(throws: StudioSocketError.alreadyRunning) {
            try other.start(demo: true, onRequest: { _, _ in Data([0]) }, onDisconnect: { _ in })
        }
        await #expect(throws: StudioSocketError.unavailable) { try await rig.send(live) }
        try other.start(demo: false, onRequest: { _, _ in Data([0]) }, onDisconnect: { _ in })
        #expect(try await rig.send(demo) == Data([42]))
        #expect(try await rig.send(live) == Data([0]))
        server.stop()
        try server.start(demo: true, onRequest: { _, _ in Data([7]) }, onDisconnect: { _ in })
        #expect(try await rig.send(demo) == Data([7]))
        #expect(try await rig.send(live) == Data([0]))
    }

    @Test func rejectsUnsafePathsAndOnlyRecoversStaleSockets() throws {
        let rig = Fixture()
        let server = StudioSocketServer(endpoint: rig.endpoint)
        defer { server.stop() }
        func start() throws {
            try server.start(demo: true, onRequest: { _, data in data }, onDisconnect: { _ in })
        }
        try rig.endpoint.checkDirectory(create: true)
        try #require(chmod(rig.directory, 0o755) == 0)
        #expect(throws: StudioSocketError.unsafeLocation) { try start() }
        try #require(chmod(rig.directory, 0o700) == 0)
        let path = rig.endpoint.path(demo: true)
        let file = URL(fileURLWithPath: path)
        try Data([8]).write(to: file)
        #expect(throws: StudioSocketError.unsafeLocation) { try start() }
        #expect(try Data(contentsOf: file) == Data([8]))
        try FileManager.default.removeItem(at: file)
        try #require(symlink("unrelated", path) == 0)
        #expect(throws: StudioSocketError.unsafeLocation) { try start() }
        try #require(unlink(path) == 0)
        let fd = try rig.raw(bind: true)
        let listening = listen(fd, 2)
        #expect(listening == 0)
        #expect(throws: StudioSocketError.alreadyRunning) { try start() }
        close(fd)
        try start()
        try #require(unlink(path) == 0)
        try Data([9]).write(to: file)
        server.stop()
        #expect(try Data(contentsOf: file) == Data([9]))
    }

    @Test func rejectsUnexpectedExecutablesBothWays() async throws {
        let rig = Fixture()
        for badServer in [false, true] {
            let server = StudioSocketServer(endpoint: badServer ? rig.endpoint : rig.other)
            let client = StudioSocketClient(demo: true, endpoint: badServer ? rig.other : rig.endpoint)
            defer { client.close(); server.stop() }
            try server.start(demo: true, onRequest: { _, data in
                Issue.record("An unverified connection reached the application")
                return data
            }, onDisconnect: { _ in })
            await #expect(throws: StudioSocketError.self) { try await rig.send(client) }
        }
    }

    @Test func independentlyRevokesConnectionsAndCancelsPendingWork() async throws {
        let rig = Fixture()
        let server = StudioSocketServer(endpoint: rig.endpoint)
        let first = StudioSocketClient(demo: true, endpoint: rig.endpoint)
        let second = StudioSocketClient(demo: true, endpoint: rig.endpoint)
        defer { first.close(); second.close(); server.stop() }
        var ids = [UUID](), lost = [UUID](), cancelled = false
        try server.start(demo: true, onRequest: { id, data in
            ids.append(id)
            if data == Data([1]) {
                do { try await Task.sleep(for: .seconds(10)) } catch { cancelled = true }
            }
            return data
        }, onDisconnect: { lost.append($0) })
        let pending = Task.detached { try first.request(Data([1])) }
        try await waitFor { ids.count == 1 }
        #expect(try await rig.send(second) == Data([42]))
        first.close()
        await #expect(throws: StudioSocketError.disconnected) { try await pending.value }
        try await waitFor { cancelled && lost.count == 1 }
        try #require(ids.count == 2)
        #expect(ids[0] != ids[1])
        #expect(lost == [ids[0]])
        #expect(try await rig.send(second) == Data([42]))
        server.disconnect(ids[1])
        #expect(try await rig.send(second) == Data([42]))
        try #require(ids.count == 4)
        #expect(ids[1] == ids[2])
        #expect(ids[1] != ids[3])
        #expect(lost == [ids[0], ids[1]])
    }

    @Test func boundedFramesAndNoReplayAfterLostResponse() async throws {
        let rig = Fixture()
        let server = StudioSocketServer(endpoint: rig.endpoint)
        let client = StudioSocketClient(demo: true, endpoint: rig.endpoint)
        defer { client.close(); server.stop() }
        var received = [Int](), lost = 0
        try server.start(demo: true, onRequest: { id, data in
            received.append(data.count)
            switch data.count {
            case 1: server.disconnect(id)
            case 2: return Data(count: 4 * 1024 * 1024 + 1)
            default: break
            }
            return Data(repeating: 7, count: 4 * 1024 * 1024)
        }, onDisconnect: { _ in lost += 1 })
        let malformed = try rig.raw()
        defer { close(malformed) }
        var header = UInt32.max
        #expect(write(malformed, &header, 4) == 4)
        try await waitFor { lost == 1 }
        let maxRequest = 512 * 1024
        await #expect(throws: StudioSocketError.invalidFrame) { try await rig.send(client, Data(count: maxRequest + 1)) }
        await #expect(throws: StudioSocketError.disconnected) { try await rig.send(client) }
        await #expect(throws: StudioSocketError.disconnected) { try await rig.send(client, Data(count: 2)) }
        let data = try await rig.send(client, Data(count: maxRequest))
        #expect(data == Data(repeating: 7, count: 4 * 1024 * 1024))
        #expect(received == [1, 2, maxRequest])
    }
}
