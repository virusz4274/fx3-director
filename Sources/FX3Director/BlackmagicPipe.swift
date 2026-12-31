import Darwin
import Foundation
import os

protocol BlackmagicChannel: Sendable {
    func exchange(_ request: Data, timeout: Duration) async throws -> Data
    func finish() async throws
}

enum BlackmagicPipeError: LocalizedError {
    case unavailable, closed, framing, timeout, shutdown

    var errorDescription: String? {
        switch self {
        case .unavailable: return "The Blackmagic Camera helper is unavailable."
        case .closed: return "The Blackmagic Camera connection has closed."
        case .framing: return "The Blackmagic Camera helper sent an incomplete or invalid message."
        case .timeout: return "The Blackmagic Camera helper timed out. Check the phone before reconnecting."
        case .shutdown: return "The Blackmagic Camera helper did not stop. Check the phone before reconnecting."
        }
    }
}

/// One helper per camera session. Only the serial queue touches the pipes.
/// The caller encodes and decodes JSON. The transport enforces line boundaries
/// and never replays a request, even if its outcome is unknown.
final class BlackmagicPipe: BlackmagicChannel, @unchecked Sendable {
    /// Explicitly supplied only by tests that launch a disconnected helper.
    struct TestIsolation {
        let home: URL
        let temporaryDirectory: URL
    }

    private static let limit = 4 * 1024 * 1024
    private let queue = DispatchQueue(label: "studio.blackmagic.pipe", qos: .userInitiated)
    private let child = Process()
    private let input = Pipe(), output = Pipe()
    private let exited = DispatchSemaphore(value: 0)
    private let cleanup = DispatchGroup()
    private var started = false
    private var closed = false

    /// The complete environment supplied to Process, before any platform
    /// launcher adds its own variables to the executed interpreter.
    static func launchEnvironment(testIsolation: TestIsolation?) -> [String: String] {
        var environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "en_US.UTF-8",
                           "NO_PROXY": "*", "no_proxy": "*"]
        if let testIsolation {
            environment["HOME"] = testIsolation.home.path
            environment["CFFIXED_USER_HOME"] = testIsolation.home.path
            environment["TMPDIR"] = testIsolation.temporaryDirectory.path
        }
        return environment
    }

    init(python: URL, script: URL, testIsolation: TestIsolation? = nil) {
        child.executableURL = python
        child.arguments = ["-I", "-B", "-u", script.path]
        if let testIsolation { child.currentDirectoryURL = testIsolation.home }
        child.environment = Self.launchEnvironment(testIsolation: testIsolation)
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        child.terminationHandler = { [exited] _ in exited.signal() }
    }

    deinit { close() }

    func exchange(_ request: Data, timeout: Duration) async throws -> Data {
        let deadline = ContinuousClock.now + timeout
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { reply in
                queue.async {
                    // Cancel queued work. Once sent, consume the response so the
                    // caller can still reconcile a successful camera command.
                    guard !cancelled.withLock({ $0 }) else {
                        reply.resume(throwing: CancellationError())
                        return
                    }
                    do { reply.resume(returning: try self.transact(request, until: deadline)) }
                    catch {
                        self.close()
                        reply.resume(throwing: error)
                    }
                }
            }
        } onCancel: { cancelled.withLock { $0 = true } }
    }

    private func transact(_ request: Data, until deadline: ContinuousClock.Instant) throws -> Data {
        guard !closed else { throw BlackmagicPipeError.closed }
        guard !request.isEmpty, request.count <= Self.limit, !request.contains(10), !request.contains(13)
        else { throw BlackmagicPipeError.framing }
        guard ContinuousClock.now < deadline else { throw BlackmagicPipeError.timeout }
        let writer = input.fileHandleForWriting.fileDescriptor
        let reader = output.fileHandleForReading.fileDescriptor
        if !started {
            guard fcntl(writer, F_SETNOSIGPIPE, 1) != -1,
                  fcntl(writer, F_SETFL, O_NONBLOCK) != -1,
                  fcntl(reader, F_SETFL, O_NONBLOCK) != -1 else { throw BlackmagicPipeError.unavailable }
            do { try child.run() } catch { throw BlackmagicPipeError.unavailable }
            started = true
        }
        // Any unsolicited bytes would be mistaken for the next reply.
        var byte: UInt8 = 0
        let pending = Darwin.read(reader, &byte, 1)
        guard pending < 0, errno == EAGAIN else { throw BlackmagicPipeError.framing }

        var message = request
        message.append(10)
        try message.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                guard ContinuousClock.now < deadline else { throw BlackmagicPipeError.timeout }
                let n = Darwin.write(writer, bytes.baseAddress! + offset, bytes.count - offset)
                if n > 0 { offset += n }
                else if n < 0 && errno == EAGAIN { try wait(writer, POLLOUT, until: deadline) }
                else if n >= 0 || errno != EINTR { throw BlackmagicPipeError.closed }
            }
        }

        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while ContinuousClock.now < deadline {
            let n = Darwin.read(reader, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n < 0 && errno == EAGAIN { try wait(reader, POLLIN, until: deadline); continue }
            guard n > 0 else { throw BlackmagicPipeError.framing }
            let bytes = chunk.prefix(n)
            let newline = bytes.firstIndex(of: 10)
            let length = newline ?? n
            guard data.count + length <= Self.limit, !bytes.contains(13) else { throw BlackmagicPipeError.framing }
            data.append(contentsOf: bytes.prefix(length))
            if let newline {
                guard newline == n - 1, !data.isEmpty else { throw BlackmagicPipeError.framing }
                return data
            }
        }
        throw BlackmagicPipeError.timeout
    }

    /// Both directions share one deadline. Poll wakes as soon as a descriptor
    /// is ready, including when a frame arrives in several pipe-sized chunks.
    private func wait(_ fd: Int32, _ events: Int32, until deadline: ContinuousClock.Instant) throws {
        var descriptor = pollfd(fd: fd, events: Int16(events), revents: 0)
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { throw BlackmagicPipeError.timeout }
        let (seconds, attoseconds) = min(remaining, .seconds(60)).components
        let milliseconds = Int32(seconds * 1000 + attoseconds / 1_000_000_000_000_000 + 1)
        let result = poll(&descriptor, 1, milliseconds)
        if result < 0 && errno != EINTR { throw BlackmagicPipeError.closed }
    }

    func finish() async throws {
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            queue.async {
                self.close()
                self.cleanup.notify(queue: self.queue) {
                    if self.started && self.child.isRunning { reply.resume(throwing: BlackmagicPipeError.shutdown) }
                    else { reply.resume() }
                }
            }
        }
    }

    /// EOF lets the helper close WebRTC. Reaping also runs after transport
    /// failure or deinit, independently of the caller's timeout and lifetime.
    private func close() {
        guard !closed else { return }
        closed = true
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
        guard started, child.isRunning else { return }
        DispatchQueue.global(qos: .utility).async(group: cleanup) { [child, exited] in
            guard exited.wait(timeout: .now() + 4) == .timedOut, child.isRunning else { return }
            child.terminate()
            guard exited.wait(timeout: .now() + 1) == .timedOut, child.isRunning else { return }
            let pid = child.processIdentifier
            if pid > 1 && child.isRunning { _ = Darwin.kill(pid, SIGKILL) }
            _ = exited.wait(timeout: .now() + 1)
        }
    }
}
