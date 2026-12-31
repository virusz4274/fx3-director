import Foundation
import Darwin
import CryptoKit
import StudioCore

typealias AIJSON = [String: Any]

struct AIQuery: Sendable {
    let id = UUID()
    let job: AIJob
    let task: AdvisorTask
    let system: String
    let text: String
    let images: [Data]
    let schema: String
}

struct AIReply: Sendable {
    let answer: Data
    let model: String?
    let tokens: Int?
}

protocol AIProvider: Sendable {
    var id: String { get }
    var label: String { get }
    func discover() async throws -> AIModelCatalog
    func answer(_ query: AIQuery) async throws -> AIReply
}

struct AIProviderRegistry {
    let providers: [any AIProvider]

    func provider(_ id: String) throws -> any AIProvider {
        guard let provider = providers.first(where: { $0.id == id }) else { throw AIError.disabled }
        return provider
    }
}

/// Protocol-level tests use recorded lines. This pipe carries metadata and requests, never a shell command.
protocol AIStream: AnyObject {
    func send(_ object: AIJSON) throws
    func next() throws -> AIJSON
    func endInput()
}

enum AIRuntime {
    static func binary(_ name: String) throws -> URL {
        let home = NSHomeDirectory()
        var paths = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.claude/local"]
        paths += (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        var candidates = paths.filter { $0.hasPrefix("/") }.map { $0 + "/" + name }
        if let override = UserDefaults.standard.string(forKey: "advisor.\(name).executable"), !override.isEmpty {
            candidates = [override]
        }
        guard let path = candidates.first(where: { $0.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: $0) })
        else { throw AIError.missing }
        return URL(fileURLWithPath: path)
    }

    static func scope(_ binary: URL, _ version: String, _ account: AIJSON) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: [binary.path, version, account], options: .sortedKeys)
        return Data(SHA256.hash(data: data)).base64EncodedString()
    }

    static func version(_ binary: URL, marker: String) async throws -> String {
        let data = try await run(binary, ["--version"], seconds: 5) { try $0.readAll() }
        guard data.count < 1024, let version = String(data: data, encoding: .utf8),
              version.lowercased().contains(marker.lowercased()) else { throw AIError.missing }
        return version.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func run<T: Sendable>(_ binary: URL, _ arguments: [String], seconds: Int, mergeDiagnostics: Bool = false,
                                 _ work: @escaping @Sendable (AIPipe) throws -> T) async throws -> T {
        let cancellation = AICancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let value: T = try {
                            let pipe = try AIPipe(binary, arguments, seconds: seconds, cancellation: cancellation,
                                                  mergeDiagnostics: mergeDiagnostics)
                            defer { pipe.close() }
                            let result = try work(pipe)
                            try pipe.check()
                            return result
                        }()
                        if cancellation.cancelled { throw CancellationError() }
                        continuation.resume(returning: value)
                    } catch is CancellationError { continuation.resume(throwing: CancellationError()) }
                    catch let error as AIError { continuation.resume(throwing: error) }
                    catch { continuation.resume(throwing: AIError.request) }
                }
            }
        } onCancel: { cancellation.cancel() }
    }
}

private final class AICancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    var cancelled: Bool { lock.withLock { stopped } }
    func cancel() { lock.withLock { stopped = true } }
}

/// Synchronous on a worker, one owner per subprocess. Both pipe directions share the same deadline.
final class AIPipe: AIStream {
    private let process = Process()
    private let input = Pipe(), output = Pipe()
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let cancellation: AICancellation
    private let deadline: ContinuousClock.Instant
    private var pending = Data()
    private var total = 0
    private var inputOpen = true
    private var reader: Int32 { output.fileHandleForReading.fileDescriptor }
    private var writer: Int32 { input.fileHandleForWriting.fileDescriptor }

    fileprivate init(_ binary: URL, _ arguments: [String], seconds: Int, cancellation: AICancellation,
                     mergeDiagnostics: Bool) throws {
        self.cancellation = cancellation
        deadline = .now + .seconds(seconds)
        try check()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        process.currentDirectoryURL = directory
        process.executableURL = binary
        process.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        for key in ["CLAUDECODE", "CODEX_THREAD_ID", "CODEX_INTERNAL_ORIGINATOR_OVERRIDE", "CODEX_APP_SERVER_URL",
                    "OPENAI_BASE_URL",
                    "ANTHROPIC_BASE_URL", "NODE_OPTIONS", "NODE_PATH"] { env[key] = nil }
        env["PATH"] = binary.deletingLastPathComponent().path + ":/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
        process.environment = env
        process.standardInput = input
        process.standardOutput = output
        if mergeDiagnostics { process.standardError = output }
        else { process.standardError = FileHandle.nullDevice }
        do {
            guard fcntl(writer, F_SETNOSIGPIPE, 1) != -1,
                  fcntl(writer, F_SETFL, O_NONBLOCK) != -1, fcntl(reader, F_SETFL, O_NONBLOCK) != -1
            else { throw AIError.request }
            try process.run()
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw AIError.missing
        }
    }

    func check() throws {
        if cancellation.cancelled { throw CancellationError() }
        if ContinuousClock.now >= deadline { throw AIError.timeout }
    }

    private func wait(_ fd: Int32, _ flags: Int32) throws {
        var descriptor = pollfd(fd: fd, events: Int16(flags), revents: 0)
        while true {
            try check()
            let status = poll(&descriptor, 1, 50)
            if status > 0 { return }
            if status < 0 && errno != EINTR { throw AIError.request }
        }
    }

    func send(_ object: AIJSON) throws {
        let data = try JSONSerialization.data(withJSONObject: object) + Data([10])
        guard data.count < 16 << 20, inputOpen else { throw AIError.request }
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < data.count {
                try wait(writer, POLLOUT)
                let written = Darwin.write(writer, bytes.baseAddress!.advanced(by: offset), data.count - offset)
                if written > 0 { offset += written }
                else if errno != EAGAIN && errno != EINTR { throw AIError.request }
            }
        }
    }

    /// Best effort even after normal writes have been cancelled. Never block cleanup.
    func interrupt(_ object: AIJSON) {
        guard inputOpen, var bytes = try? JSONSerialization.data(withJSONObject: object) else { return }
        bytes.append(10)
        _ = bytes.withUnsafeBytes { Darwin.write(writer, $0.baseAddress, $0.count) }
    }

    private func fill() throws -> Bool {
        var bytes = [UInt8](repeating: 0, count: 16384)
        while true {
            try wait(reader, POLLIN)
            let count = Darwin.read(reader, &bytes, bytes.count)
            if count == 0 { return false }
            if count < 0 {
                if errno == EAGAIN || errno == EINTR { continue }
                throw AIError.request
            }
            total += count
            guard total <= 24 << 20 else { throw AIError.protocolFailure }
            pending.append(contentsOf: bytes.prefix(count))
            return true
        }
    }

    func next() throws -> AIJSON {
        while true {
            try check()
            if let newline = pending.firstIndex(of: 10) {
                let line = pending[..<newline]
                pending.removeSubrange(...newline)
                if line.isEmpty { continue }
                guard let object = try? JSONSerialization.jsonObject(with: line) as? AIJSON else { throw AIError.protocolFailure }
                return object
            }
            guard try fill() else { throw AIError.request }
        }
    }

    func readAll() throws -> Data {
        endInput()
        while try fill() {}
        return pending
    }

    func readExit() throws -> (Int32, Data) {
        let bytes = try readAll()
        while process.isRunning { try check(); usleep(5_000) }
        return (process.terminationStatus, bytes)
    }

    func endInput() {
        guard inputOpen else { return }
        try? input.fileHandleForWriting.close()
        inputOpen = false
    }

    func close() {
        endInput()
        for _ in 0..<10 where process.isRunning { usleep(10_000) }
        if process.isRunning {
            process.terminate()
            for _ in 0..<20 where process.isRunning { usleep(10_000) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        try? output.fileHandleForReading.close()
        try? FileManager.default.removeItem(at: directory)
    }
}
