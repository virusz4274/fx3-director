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
            var noSignal: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal))) == 0 else {
                close(fd)
                throw StudioSocketError.unavailable
            }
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

        func sendRaw(_ fd: Int32, _ bytes: [UInt8]) throws {
            let written = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!, $0.count, 0) }
            try #require(written == bytes.count)
        }

        func receiveRaw(_ fd: Int32, count: Int) async throws -> [UInt8] {
            var bytes: [UInt8] = []
            let deadline = ContinuousClock.now + .seconds(3)
            while bytes.count < count && .now < deadline {
                var chunk = [UInt8](repeating: 0, count: count - bytes.count)
                let received = recv(fd, &chunk, chunk.count, MSG_DONTWAIT)
                if received > 0 { bytes.append(contentsOf: chunk.prefix(received)); continue }
                if received == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                    throw StudioSocketError.disconnected
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(bytes.count == count)
            return bytes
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

    @Test func selfTestEndpointsAreUniquePrivateAndDemoOnly() async throws {
        let first = try StudioSelfTestEndpoint.create()
        let second = try StudioSelfTestEndpoint.create()
        defer { _ = first.removeDirectoryIfEmpty(); _ = second.removeDirectoryIfEmpty() }
        #expect(first.socketPath != second.socketPath)
        #expect(first.socketPath.hasPrefix("/private/tmp/fx3-mcptest-"))
        var info = stat()
        try #require(lstat(first.directoryPath, &info) == 0)
        #expect(info.st_uid == geteuid() && info.st_mode == S_IFDIR | 0o700)

        let endpoint = StudioEndpoint(directory: first.directoryPath,
                                      expectedExecutable: Bundle.main.executableURL!.resolvingSymlinksInPath(),
                                      selfTest: first)
        #expect(StudioEndpoint.isolated(first, server: true).expectedExecutable ==
                StudioEndpoint.bundled(server: true).expectedExecutable)
        #expect(StudioEndpoint.isolated(first, server: false).expectedExecutable ==
                StudioEndpoint.bundled(server: false).expectedExecutable)
        #expect(StudioEndpoint.bundled(server: true).path(demo: true) == "/private/tmp/fx3director-\(geteuid())/demo.sock")
        #expect(StudioEndpoint.bundled(server: true).path(demo: false) == "/private/tmp/fx3director-\(geteuid())/studio.sock")
        let server = StudioSocketServer(endpoint: endpoint)
        defer { server.stop() }
        #expect(throws: StudioSocketError.unsafeLocation) {
            try server.start(demo: false, onRequest: { _, data in data }, onDisconnect: { _ in })
        }
        #expect(throws: StudioSocketError.unsafeLocation) {
            _ = try StudioSocketClient(demo: false, testEndpoint: first)
        }
        try server.start(demo: true, onRequest: { _, data in data }, onDisconnect: { _ in })
        let received = try StudioSelfTestEndpoint(validatingSocketPath: first.socketPath)
        try received.validateSocket()
        #expect(!received.removeDirectoryIfEmpty()) // A helper never owns the fixture.
        let client = StudioSocketClient(demo: true, endpoint: endpoint)
        defer { client.close() }
        #expect(try await Task.detached { try client.request(Data([42])) }.value == Data([42]))
        client.close()
        server.stop()
        #expect(lstat(first.socketPath, &info) == -1 && errno == ENOENT)
        #expect(lstat(first.socketPath + ".lock", &info) == -1 && errno == ENOENT)
        #expect(first.removeDirectoryIfEmpty())
        #expect(second.removeDirectoryIfEmpty())
    }

    @Test func selfTestValidationRejectsWrongPathsPermissionsAndReplacedDirectory() throws {
        let fixture = try StudioSelfTestEndpoint.create()
        defer { _ = fixture.removeDirectoryIfEmpty() }
        for path in ["", "relative/demo.sock", fixture.socketPath + "/extra",
                     fixture.socketPath.replacingOccurrences(of: "/private/tmp/", with: "/tmp/"),
                     fixture.socketPath.replacingOccurrences(of: "demo.sock", with: "studio.sock"),
                     fixture.socketPath + "\0", "/private/tmp/" + String(repeating: "x", count: 150)] {
            #expect(throws: StudioSocketError.unsafeLocation) {
                _ = try StudioSelfTestEndpoint(validatingSocketPath: path)
            }
        }
        #expect(throws: StudioSocketError.unsafeLocation) { try fixture.validateSocket() }
        try #require(chmod(fixture.directoryPath, 0o755) == 0)
        #expect(throws: StudioSocketError.unsafeLocation) { try fixture.validateDirectory() }
        #expect(throws: StudioSocketError.unsafeLocation) {
            _ = try StudioSelfTestEndpoint(validatingSocketPath: fixture.socketPath)
        }
        try #require(chmod(fixture.directoryPath, 0o700) == 0)

        // Replace only our own empty fixture with a different directory. The
        // pinned endpoint must neither accept nor remove that replacement.
        try #require(rmdir(fixture.directoryPath) == 0)
        try #require(mkdir(fixture.directoryPath, 0o700) == 0)
        var replacement = stat()
        try #require(lstat(fixture.directoryPath, &replacement) == 0)
        defer {
            var current = stat()
            if lstat(fixture.directoryPath, &current) == 0,
               current.st_dev == replacement.st_dev, current.st_ino == replacement.st_ino,
               current.st_mode & S_IFMT == S_IFDIR { _ = rmdir(fixture.directoryPath) }
        }
        #expect(throws: StudioSocketError.unsafeLocation) { try fixture.validateDirectory() }
        #expect(!fixture.removeDirectoryIfEmpty())
        var current = stat()
        #expect(lstat(fixture.directoryPath, &current) == 0 && current.st_ino == replacement.st_ino)
    }

    @Test func selfTestDirectorySymlinkIsNeverFollowedOrRemovedByEndpoint() throws {
        let fixture = try StudioSelfTestEndpoint.create()
        try #require(rmdir(fixture.directoryPath) == 0)
        try #require(symlink("/private/tmp", fixture.directoryPath) == 0)
        var link = stat()
        try #require(lstat(fixture.directoryPath, &link) == 0 && link.st_mode & S_IFMT == S_IFLNK)
        defer {
            var current = stat()
            if lstat(fixture.directoryPath, &current) == 0, current.st_dev == link.st_dev,
               current.st_ino == link.st_ino, current.st_mode & S_IFMT == S_IFLNK { _ = unlink(fixture.directoryPath) }
        }
        #expect(throws: StudioSocketError.unsafeLocation) {
            _ = try StudioSelfTestEndpoint(validatingSocketPath: fixture.socketPath)
        }
        #expect(throws: StudioSocketError.unsafeLocation) { try fixture.validateDirectory() }
        #expect(!fixture.removeDirectoryIfEmpty())
        var current = stat()
        #expect(lstat(fixture.directoryPath, &current) == 0 && current.st_ino == link.st_ino)
    }

    @Test func selfTestListenerNeverRecoversExistingEntriesAndPreservesReplacements() throws {
        let fixture = try StudioSelfTestEndpoint.create()
        let server = StudioSocketServer(testEndpoint: fixture)
        var owned = [(String, dev_t, ino_t, mode_t)]()
        defer {
            server.stop()
            for (path, device, inode, type) in owned {
                var current = stat()
                if lstat(path, &current) == 0, current.st_dev == device, current.st_ino == inode,
                   current.st_mode & S_IFMT == type { _ = unlink(path) }
            }
            _ = fixture.removeDirectoryIfEmpty()
        }
        func remember(_ path: String) throws -> stat {
            var info = stat()
            try #require(lstat(path, &info) == 0)
            owned.append((path, info.st_dev, info.st_ino, info.st_mode & S_IFMT))
            return info
        }
        func createFile(_ path: String, byte: UInt8) throws {
            let fd = open(path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
            try #require(fd >= 0)
            defer { close(fd) }
            var byte = byte
            try #require(Darwin.write(fd, &byte, 1) == 1)
            _ = try remember(path)
        }
        func start() throws {
            try server.start(demo: true, onRequest: { _, data in data }, onDisconnect: { _ in })
        }

        // A stale socket remains untouched: the test listener does not try a
        // connection or apply the normal listener's stale-socket recovery.
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: fixture.socketPath.utf8) }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        close(fd)
        try #require(bound == 0)
        let stale = try remember(fixture.socketPath)
        #expect(throws: StudioSocketError.unsafeLocation) { try start() }
        var after = stat()
        #expect(lstat(fixture.socketPath, &after) == 0 && after.st_ino == stale.st_ino)
        try #require(unlink(fixture.socketPath) == 0)

        let lock = fixture.socketPath + ".lock"
        try createFile(lock, byte: 11)
        #expect(throws: StudioSocketError.unsafeLocation) { try start() }
        #expect(try Data(contentsOf: URL(fileURLWithPath: lock)) == Data([11]))
        try #require(unlink(lock) == 0)

        try start()
        _ = try remember(fixture.socketPath)
        _ = try remember(lock)
        try #require(unlink(fixture.socketPath) == 0 && unlink(lock) == 0)
        try createFile(fixture.socketPath, byte: 21)
        try createFile(lock, byte: 22)
        server.stop()
        #expect(try Data(contentsOf: URL(fileURLWithPath: fixture.socketPath)) == Data([21]))
        #expect(try Data(contentsOf: URL(fileURLWithPath: lock)) == Data([22]))
        #expect(!fixture.removeDirectoryIfEmpty())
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

    @Test func peerProbeDetectsClosureBeforeTheDisconnectCallbackAndNeverFollowsAnOldID() async throws {
        let rig = Fixture()
        let server = StudioSocketServer(endpoint: rig.endpoint)
        let first = StudioSocketClient(demo: true, endpoint: rig.endpoint)
        let second = StudioSocketClient(demo: true, endpoint: rig.endpoint)
        defer { first.close(); second.close(); server.stop() }
        var ids = [UUID](), lost = [UUID]()
        try server.start(demo: true, onRequest: { id, data in
            ids.append(id)
            return data
        }, onDisconnect: { lost.append($0) })
        #expect(!server.peerIsHealthy(UUID()))
        #expect(try await rig.send(first) == Data([42]))
        let original = try #require(ids.first)
        #expect(server.peerIsHealthy(original))

        // close() shuts down the other end synchronously. No main-actor event
        // can run between it and the probe to remove this connection first.
        first.close()
        #expect(lost.isEmpty)
        #expect(!server.peerIsHealthy(original))
        #expect(lost.isEmpty)
        try await waitFor { lost.contains(original) }
        #expect(!server.peerIsHealthy(original))

        #expect(try await rig.send(second) == Data([42]))
        let replacement = try #require(ids.last)
        #expect(replacement != original && server.peerIsHealthy(replacement))
        #expect(!server.peerIsHealthy(original))
        server.disconnect(replacement)
        #expect(!server.peerIsHealthy(replacement) && !server.peerIsHealthy(original))
        server.stop()
        #expect(!server.peerIsHealthy(replacement))
    }

    @Test func peerProbeAllowsAQuietVerifiedConnectionWithARequestInFlight() async throws {
        let rig = Fixture()
        let server = StudioSocketServer(endpoint: rig.endpoint)
        let client = StudioSocketClient(demo: true, endpoint: rig.endpoint)
        var id: UUID?, release: CheckedContinuation<Void, Never>?
        try server.start(demo: true, onRequest: { current, data in
            id = current
            await withCheckedContinuation { continuation in release = continuation }
            return data
        }, onDisconnect: { _ in })
        let pending = Task.detached { try client.request(Data([42])) }
        defer {
            if let continuation = release { release = nil; continuation.resume() }
            pending.cancel()
            client.close()
            server.stop()
        }
        try await waitFor { release != nil }
        let connection = try #require(id)
        #expect(server.peerIsHealthy(connection))
        let continuation = try #require(release)
        release = nil
        continuation.resume()
        #expect(try await pending.value == Data([42]))
        #expect(server.peerIsHealthy(connection))
    }

    @Test func peerProbeNeverConsumesOrSendsFramesAndRejectsUnreadInput() async throws {
        let rig = Fixture()
        let server = StudioSocketServer(endpoint: rig.endpoint)
        defer { server.stop() }
        var ids = [UUID](), requests = [Data]()
        try server.start(demo: true, onRequest: { id, data in
            ids.append(id)
            requests.append(data)
            return data
        }, onDisconnect: { _ in })
        let fd = try rig.raw()
        defer { close(fd) }
        let first: [UInt8] = [0, 0, 0, 1, 42]
        try rig.sendRaw(fd, first)
        #expect(try await rig.receiveRaw(fd, count: first.count) == first)
        let id = try #require(ids.first)
        #expect(server.peerIsHealthy(id))
        #expect(server.peerIsHealthy(id))
        var clientEvent = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        #expect(poll(&clientEvent, 1, 0) == 0) // The probes emitted no bytes.

        // While this actor is still executing, the server's read source cannot
        // consume the new frame. Repeated probes must leave it intact.
        let second: [UInt8] = [0, 0, 0, 1, 43]
        try rig.sendRaw(fd, second)
        #expect(!server.peerIsHealthy(id))
        #expect(!server.peerIsHealthy(id))
        #expect(requests == [Data([42])])
        #expect(try await rig.receiveRaw(fd, count: second.count) == second)
        #expect(requests == [Data([42]), Data([43])])
        #expect(server.peerIsHealthy(id))

        // A partial header is also ambiguous after the read source has had an
        // opportunity to buffer it in user space, even if the kernel is empty.
        try rig.sendRaw(fd, [0, 0])
        try await Task.sleep(for: .milliseconds(30))
        #expect(!server.peerIsHealthy(id))
        try rig.sendRaw(fd, [0, 1, 44])
        #expect(try await rig.receiveRaw(fd, count: first.count) == [0, 0, 0, 1, 44])
        #expect(requests == [Data([42]), Data([43]), Data([44])])
        #expect(server.peerIsHealthy(id))

        // A queued frame plus an immediate half-close must also fail closed.
        try rig.sendRaw(fd, [0, 0, 0, 1, 45])
        try #require(shutdown(fd, SHUT_WR) == 0)
        #expect(!server.peerIsHealthy(id))
        #expect(requests == [Data([42]), Data([43]), Data([44])])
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
