import Darwin
import Foundation
import Security

public enum StudioSocketError: Error, Equatable {
    case unavailable, alreadyRunning, unsafeLocation, wrongPeer, invalidFrame, disconnected, timeout
}

/// Validate the containing app before launching the helper or registering its
/// path. Checking the helper's own ad hoc signature alone would allow replacement.
public enum StudioBundle {
    public static func containsVerifiedHelper(_ url: URL) -> Bool {
        let expected = StudioEndpoint.bundled(server: true).expectedExecutable
        guard url.resolvingSymlinksInPath().path == expected.path,
              FileManager.default.isExecutableFile(atPath: expected.path) else { return false }
        var app: SecCode?, bundle: SecStaticCode?
        guard SecCodeCopySelf([], &app) == errSecSuccess, let app,
              SecCodeCheckValidity(app, [], nil) == errSecSuccess,
              SecCodeCopyStaticCode(app, [], &bundle) == errSecSuccess, let bundle else { return false }
        return SecStaticCodeCheckValidity(bundle, [], nil) == errSecSuccess
    }
}

/// The public entry points always use the signed sibling in this running bundle.
/// Tests supply a separate directory and the signed test runner as both endpoints.
struct StudioEndpoint: Sendable {
    let directory: String
    let expectedExecutable: URL

    static func bundled(server: Bool) -> Self {
        let contents = Bundle.main.executableURL?.resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent() ?? URL(fileURLWithPath: "/")
        return Self(directory: "/private/tmp/fx3director-\(geteuid())",
                    expectedExecutable: contents.appendingPathComponent(server ? "Helpers/StudioMCP" : "MacOS/FX3Director"))
    }

    func path(demo: Bool) -> String { directory + (demo ? "/demo.sock" : "/studio.sock") }

    func checkDirectory(create: Bool) throws {
        if create && mkdir(directory, 0o700) != 0 && errno != EEXIST { throw StudioSocketError.unsafeLocation }
        var info = stat()
        guard lstat(directory, &info) == 0 else { throw StudioSocketError.unavailable }
        guard info.st_uid == geteuid(), info.st_mode == S_IFDIR | 0o700 else { throw StudioSocketError.unsafeLocation }
    }

    /// Use the kernel's connection-bound audit token. Labels and PIDs supplied by a client
    /// are never trusted. Ad hoc builds have no developer team identity to compare.
    func verify(_ fd: Int32) throws {
        var uid: uid_t = 0, gid: gid_t = 0, token = audit_token_t()
        var size = socklen_t(MemoryLayout.size(ofValue: token))
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
              size == MemoryLayout.size(ofValue: token) else { throw StudioSocketError.wrongPeer }
        // Check the containing app's seal on both ends. A replacement helper
        // with a valid standalone signature must not pass as bundled code.
        if expectedExecutable.lastPathComponent == "StudioMCP",
           !StudioBundle.containsVerifiedHelper(expectedExecutable) {
            throw StudioSocketError.wrongPeer
        }
        let attributes = [kSecGuestAttributeAudit as String: withUnsafeBytes(of: token) { Data($0) }] as CFDictionary
        var peer: SecCode?, running: SecStaticCode?, expected: SecStaticCode?
        var signature: CFDictionary?, local: CFDictionary?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &peer) == errSecSuccess, let peer,
              SecCodeCheckValidity(peer, [], nil) == errSecSuccess,
              SecCodeCopyStaticCode(peer, [], &running) == errSecSuccess, let running,
              SecCodeCopySigningInformation(running, [], &signature) == errSecSuccess,
              let info = signature as? [String: Any],
              let executable = info[kSecCodeInfoMainExecutable as String] as? URL,
              executable.resolvingSymlinksInPath().path == expectedExecutable.path,
              let hash = info[kSecCodeInfoUnique as String] as? Data,
              SecStaticCodeCreateWithPath(expectedExecutable as CFURL, [], &expected) == errSecSuccess, let expected,
              SecStaticCodeCheckValidity(expected, [], nil) == errSecSuccess,
              SecCodeCopySigningInformation(expected, [], &local) == errSecSuccess,
              (local as? [String: Any])?[kSecCodeInfoUnique as String] as? Data == hash
        else { throw StudioSocketError.wrongPeer }
    }
}

// Keep a descriptor alive through dispatch-source cancellation and concurrent shutdown.
// Only deinit closes it, avoiding races with descriptor reuse.
private final class Socket: Sendable {
    static let requestLimit = 512 * 1024, responseLimit = 4 * 1024 * 1024
    let fd: Int32

    init(_ fd: Int32 = socket(AF_UNIX, SOCK_STREAM, 0)) throws {
        guard fd >= 0 else { throw StudioSocketError.unavailable }
        self.fd = fd
        var yes: Int32 = 1
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes))) == 0
        else { throw StudioSocketError.unavailable }
    }

    deinit { Darwin.close(fd) }

    func address(_ path: String, bind: Bool = false) throws -> Int32 {
        var address = sockaddr_un()
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path), !path.utf8.contains(0)
        else { throw StudioSocketError.unsafeLocation }
        let length = MemoryLayout<sockaddr_un>.size
        address.sun_len = UInt8(length)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                let status = bind ? Darwin.bind(fd, $0, socklen_t(length)) : Darwin.connect(fd, $0, socklen_t(length))
                return status == 0 ? 0 : errno
            }
        }
    }

    static func frame(_ data: Data, limit: Int) throws -> Data {
        guard (1...limit).contains(data.count) else { throw StudioSocketError.invalidFrame }
        return withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) } + data
    }

    static func length(_ header: Data, limit: Int) throws -> Int {
        let count = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
        guard (1...limit).contains(count) else { throw StudioSocketError.invalidFrame }
        return count
    }
}

/// A lock per mode serializes creation and cleanup. Only remove the exact socket
/// we bound or a same-owner socket with a confirmed refused connection.
private final class Listener {
    let socket: Socket
    private let lock: Int32, path: String, inode: ino_t
    init(_ endpoint: StudioEndpoint, demo: Bool) throws {
        try endpoint.checkDirectory(create: true)
        let path = endpoint.path(demo: demo)
        let lock = open(path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard lock >= 0 else { throw StudioSocketError.unsafeLocation }
        do {
            var info = stat()
            guard fstat(lock, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
                  info.st_mode == S_IFREG | 0o600 else { throw StudioSocketError.unsafeLocation }
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw StudioSocketError.alreadyRunning }
            if lstat(path, &info) == 0 {
                guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFSOCK else {
                    throw StudioSocketError.unsafeLocation
                }
                guard try Socket().address(path) == ECONNREFUSED else { throw StudioSocketError.alreadyRunning }
                guard Self.unlinkOwned(path, info.st_ino) else { throw StudioSocketError.unsafeLocation }
            } else if errno != ENOENT { throw StudioSocketError.unsafeLocation }
            socket = try Socket()
            guard try socket.address(path, bind: true) == 0, lstat(path, &info) == 0,
                  info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFSOCK else { throw StudioSocketError.unavailable }
            guard chmod(path, 0o600) == 0, listen(socket.fd, 8) == 0 else {
                _ = Self.unlinkOwned(path, info.st_ino)
                throw StudioSocketError.unavailable
            }
            self.inode = info.st_ino
            self.path = path
            self.lock = lock
        } catch {
            Darwin.close(lock)
            throw error
        }
    }

    private static func unlinkOwned(_ path: String, _ inode: ino_t) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_uid == geteuid() && info.st_mode & S_IFMT == S_IFSOCK
            && info.st_ino == inode && unlink(path) == 0
    }

    deinit {
        _ = Self.unlinkOwned(path, inode)
        Darwin.close(lock)
    }
}

@MainActor public final class StudioSocketServer {
    private let endpoint: StudioEndpoint
    private var listener: Listener?
    private var source: DispatchSourceRead?
    private var peers = [UUID: Peer]()
    private var disconnected: (@MainActor (UUID) -> Void)?

    public convenience init() { self.init(endpoint: .bundled(server: true)) }
    init(endpoint: StudioEndpoint) { self.endpoint = endpoint }
    deinit { source?.cancel() }

    public func start(demo: Bool, onRequest: @escaping @MainActor (UUID, Data) async -> Data,
                      onDisconnect: @escaping @MainActor (UUID) -> Void) throws {
        guard listener == nil else { throw StudioSocketError.alreadyRunning }
        let listener = try Listener(endpoint, demo: demo)
        self.listener = listener
        disconnected = onDisconnect
        let socket = listener.socket
        let source = DispatchSource.makeReadSource(fileDescriptor: socket.fd, queue: .main)
        self.source = source
        source.setCancelHandler { withExtendedLifetime(socket) {} }
        source.setEventHandler { [weak self] in
            guard let self, self.listener?.socket === socket,
                  let stream = try? Socket(accept(socket.fd, nil, nil)), self.peers.count < 8 else { return }
            let id = UUID()
            let peer = Peer(stream) { [weak self] in self?.disconnect(id) }
            self.peers[id] = peer
            peer.start(endpoint: self.endpoint) { data in await onRequest(id, data) }
        }
        source.resume()
    }

    public func disconnect(_ id: UUID) {
        guard let peer = peers.removeValue(forKey: id) else { return }
        peer.stop()
        disconnected?(id)
    }

    public func stop() {
        source?.cancel()
        source = nil
        listener = nil
        for id in Array(peers.keys) { disconnect(id) }
        disconnected = nil
    }
}

/// Keep monitoring readability while the operator reviews a request. A hangup
/// cancels that task immediately. A second in-flight frame is a protocol error.
@MainActor private final class Peer {
    private let stream: Socket
    private let drop: @MainActor () -> Void
    private var reader: DispatchSourceRead?
    private var writer: DispatchSourceWrite?
    private var task: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var input = Data()

    init(_ stream: Socket, drop: @escaping @MainActor () -> Void) {
        self.stream = stream
        self.drop = drop
    }

    deinit {
        reader?.cancel()
        writer?.cancel()
        task?.cancel()
        timeout?.cancel()
    }

    func stop() {
        reader?.cancel()
        writer?.cancel()
        task?.cancel()
        timeout?.cancel()
        shutdown(stream.fd, SHUT_RDWR)
    }

    private func deadline(_ seconds: Int) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.drop()
        }
    }

    func start(endpoint: StudioEndpoint, request: @escaping @MainActor (Data) async -> Data) {
        deadline(5)
        task = Task { [weak self, stream] in
            do {
                try await Task.detached { try endpoint.verify(stream.fd) }.value
                guard !Task.isCancelled, let self else { return }
                self.task = nil
                let reader = DispatchSource.makeReadSource(fileDescriptor: stream.fd, queue: .main)
                self.reader = reader
                reader.setCancelHandler { withExtendedLifetime(stream) {} }
                reader.setEventHandler { [weak self] in self?.read(request) }
                reader.resume()
            } catch { self?.drop() }
        }
    }

    private func read(_ request: @escaping @MainActor (Data) async -> Data) {
        var chunk = [UInt8](repeating: 0, count: 65536)
        let count = recv(stream.fd, &chunk, chunk.count, 0)
        if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
        guard count > 0, task == nil, writer == nil else { drop(); return }
        if input.isEmpty { deadline(5) }
        input.append(contentsOf: chunk.prefix(count))
        guard input.count >= 4 else { return }
        guard let length = try? Socket.length(input, limit: Socket.requestLimit), input.count <= length + 4
        else { drop(); return }
        guard input.count == length + 4 else { return }
        let data = Data(input.dropFirst(4))
        input = Data()
        deadline(20)
        task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let reply = await request(data)
            guard !Task.isCancelled, let self else { return }
            self.task = nil
            guard let frame = try? Socket.frame(reply, limit: Socket.responseLimit) else { self.drop(); return }
            self.write(frame)
        }
    }

    private func write(_ data: Data) {
        let writer = DispatchSource.makeWriteSource(fileDescriptor: stream.fd, queue: .main)
        self.writer = writer
        var offset = 0
        writer.setCancelHandler { [stream] in withExtendedLifetime(stream) {} }
        writer.setEventHandler { [weak self] in
            guard let self else { return }
            let count = data.withUnsafeBytes {
                send(self.stream.fd, $0.baseAddress! + offset, data.count - offset, 0)
            }
            if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
            guard count > 0 else { self.drop(); return }
            offset += count
            if offset == data.count {
                self.writer?.cancel()
                self.writer = nil
                self.timeout?.cancel()
            }
        }
        writer.resume()
    }
}

/// One ordered request at a time. close() may interrupt a pending request from
/// another thread. Reconnect only before a new call, never replay sent data.
public final class StudioSocketClient: @unchecked Sendable {
    private let endpoint: StudioEndpoint
    private let demo: Bool
    private let requests = NSLock(), state = NSLock()
    private var current: Socket?

    public convenience init(demo: Bool) { self.init(demo: demo, endpoint: .bundled(server: false)) }
    init(demo: Bool, endpoint: StudioEndpoint) {
        self.demo = demo
        self.endpoint = endpoint
    }

    public func close() {
        state.withLock {
            if let current { shutdown(current.fd, SHUT_RDWR) }
            current = nil
        }
    }

    private func acquire() throws -> (Socket, Bool) {
        try state.withLock {
            if let stream = current {
                var event = pollfd(fd: stream.fd, events: Int16(POLLIN), revents: 0)
                if poll(&event, 1, 0) == 0 { return (stream, false) }
                current = nil
            }
            try endpoint.checkDirectory(create: false)
            let path = endpoint.path(demo: demo)
            var info = stat()
            guard lstat(path, &info) == 0 else { throw StudioSocketError.unavailable }
            guard info.st_uid == geteuid(), info.st_mode == S_IFSOCK | 0o600 else {
                throw StudioSocketError.unsafeLocation
            }
            let stream = try Socket()
            guard try stream.address(path) == 0 else { throw StudioSocketError.unavailable }
            current = stream
            return (stream, true)
        }
    }

    public func request(_ data: Data) throws -> Data {
        try requests.withLock {
            let frame = try Socket.frame(data, limit: Socket.requestLimit)
            let (stream, fresh) = try acquire()
            do {
                if fresh { try endpoint.verify(stream.fd) }
                let deadline = DispatchTime.now() + .seconds(25)
                func wait(_ events: Int32) throws {
                    var event = pollfd(fd: stream.fd, events: Int16(events), revents: 0)
                    while true {
                        let now = DispatchTime.now()
                        guard deadline > now else { throw StudioSocketError.timeout }
                        let ms = Int32((deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000)
                        let result = poll(&event, 1, ms)
                        if result == -1 && errno == EINTR { continue }
                        guard result != 0 else { throw StudioSocketError.timeout }
                        guard result > 0, event.revents & event.events != 0 else { throw StudioSocketError.disconnected }
                        return
                    }
                }
                try frame.withUnsafeBytes { bytes in
                    var offset = 0
                    while offset < bytes.count {
                        try wait(POLLOUT)
                        let n = send(stream.fd, bytes.baseAddress! + offset, bytes.count - offset, 0)
                        if n == -1 && (errno == EAGAIN || errno == EINTR) { continue }
                        guard n > 0 else { throw StudioSocketError.disconnected }
                        offset += n
                    }
                }
                func read(_ length: Int) throws -> Data {
                    var data = Data(count: length)
                    try data.withUnsafeMutableBytes { bytes in
                        var offset = 0
                        while offset < length {
                            try wait(POLLIN)
                            let n = recv(stream.fd, bytes.baseAddress! + offset, length - offset, 0)
                            if n == -1 && (errno == EAGAIN || errno == EINTR) { continue }
                            guard n > 0 else { throw StudioSocketError.disconnected }
                            offset += n
                        }
                    }
                    return data
                }
                let length = try Socket.length(read(4), limit: Socket.responseLimit)
                let response = try read(length)
                guard state.withLock({ current === stream }) else { throw StudioSocketError.disconnected }
                return response
            } catch {
                close()
                throw error
            }
        }
    }
}
