import AppKit
import Darwin
import Foundation

/// Runs one bundled, offline llama.cpp instance for an active voice reader.
/// The model manager verifies the selected GGUF before handing us its URL.
@MainActor final class GemmaRuntime {
    private static var bundled: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/StudioGemma")
    }

    static var available: Bool {
        #if arch(arm64)
        // This pinned Metal helper has a newer deployment target than the app.
        if #available(macOS 27, *) {
            let plugins = Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks")
            return FileManager.default.isExecutableFile(atPath: bundled.path)
                && FileManager.default.fileExists(atPath: plugins.appendingPathComponent("libggml-metal.so").path)
        }
        #endif
        return false
    }

    private let executable: URL
    private var server: GemmaServer?

    init(executable: URL? = nil) {
        self.executable = executable ?? Self.bundled
    }

    func prepare(modelURL: URL) async throws {
        try Task.checkCancellation()
        stop()
        guard executable != Self.bundled || Self.available else { throw GemmaFailure.unavailable }
        let instance = try GemmaServer(executable: executable, model: modelURL)
        server = instance
        let deadline = ContinuousClock.now + .seconds(30)
        do {
            while ContinuousClock.now < deadline {
                try check(instance)
                if FileManager.default.fileExists(atPath: instance.socket),
                   let data = try? await GemmaHTTP.request(socket: instance.socket),
                   let health = try? JSONDecoder().decode(Health.self, from: data), health.status == "ok" {
                    try check(instance)
                    return
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw GemmaFailure.unavailable
        } catch {
            if server === instance { stop() }
            throw error
        }
    }

    func answer(system: String, user: String) async throws -> String {
        guard let instance = server else { throw GemmaFailure.unavailable }
        try check(instance)
        let body = try JSONSerialization.data(withJSONObject: [
            "messages": [["role": "system", "content": system], ["role": "user", "content": user]],
            "max_tokens": 8, "temperature": 0, "seed": 11, "stream": false, "cache_prompt": true,
            "chat_template_kwargs": ["enable_thinking": false]
        ])
        let data = try await GemmaHTTP.request(socket: instance.socket, body: body)
        try check(instance)
        let result = try JSONDecoder().decode(Completion.self, from: data)
        guard let content = result.choices.first?.message.content else { throw GemmaFailure.unavailable }
        return content.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func stop() {
        server?.shutdown()
        server = nil
    }

    private func check(_ instance: GemmaServer) throws {
        try Task.checkCancellation()
        guard server === instance else { throw CancellationError() }
        guard instance.process.isRunning else { throw GemmaFailure.unavailable }
    }

    private struct Health: Decodable { let status: String }
    private struct Completion: Decodable {
        struct Message: Decodable { let content: String }
        struct Choice: Decodable { let message: Message }
        let choices: [Choice]
    }
}

private enum GemmaFailure: LocalizedError {
    case unavailable
    var errorDescription: String? { "The local Gemma helper is unavailable." }
}

private final class GemmaServer {
    let process = Process()
    let socket: String
    private var onQuit: NSObjectProtocol?

    init(executable: URL, model: URL) throws {
        // Keep below sockaddr_un.sun_path even for long home and app names.
        let directory = "/tmp/fx3-gemma-" + UUID().uuidString
        let path = directory + "/match.sock"
        socket = path
        guard mkdir(directory, 0o700) == 0 else { throw GemmaFailure.unavailable }
        process.executableURL = executable
        let frameworks = executable.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Frameworks")
        if FileManager.default.fileExists(atPath: frameworks.path) {
            process.currentDirectoryURL = frameworks
        }
        process.arguments = [
            "--host", path, "--offline", "-m", model.path, "-c", "2048", "--parallel", "1",
            "-ngl", "auto", "--no-webui", "--no-mmproj", "--reasoning", "off", "--jinja",
            "--cache-ram", "0", "--no-slots", "--log-disable"
        ]
        // Inherited LLAMA_ARG_* options could enable extra listeners or external tools.
        process.environment = ProcessInfo.processInfo.environment.filter {
            ["HOME", "TMPDIR", "USER", "LANG", "LC_ALL"].contains($0.key)
        }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in
            unlink(path)
            rmdir(directory)
        }
        do { try process.run() }
        catch {
            rmdir(directory)
            throw GemmaFailure.unavailable
        }
        onQuit = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [process] _ in
            // The app may exit before the termination handler can clean up.
            unlink(path)
            rmdir(directory)
            if process.isRunning { process.terminate() }
        }
    }

    func shutdown() {
        guard let onQuit else { return }
        NotificationCenter.default.removeObserver(onQuit)
        self.onQuit = nil
        unlink(socket)
        rmdir((socket as NSString).deletingLastPathComponent)
        guard process.isRunning else { return }
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [process] in
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    deinit { shutdown() }
}

/// Only fixed, non-streaming endpoints on this session's private Unix socket.
/// Blocking local I/O stays off the main actor and out of Swift's cooperative pool.
private enum GemmaHTTP {
    static func request(socket: String, body: Data? = nil) async throws -> Data {
        try await withCheckedThrowingContinuation { reply in
            DispatchQueue.global(qos: .userInitiated).async {
                reply.resume(with: Result { try exchange(path: socket, body: body) })
            }
        }
    }

    private static func exchange(path: String, body: Data?) throws -> Data {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw GemmaFailure.unavailable }
        defer { Darwin.close(fd) }
        var yes: Int32 = 1
        var timeout = timeval(tv_sec: body == nil ? 1 : 3, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size) == 0 else { throw GemmaFailure.unavailable }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { throw GemmaFailure.unavailable }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { throw GemmaFailure.unavailable }

        let endpoint = body == nil ? "GET /health" : "POST /v1/chat/completions"
        let header = "\(endpoint) HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" +
            "Content-Type: application/json\r\nContent-Length: \(body?.count ?? 0)\r\n\r\n"
        let request = Data(header.utf8) + (body ?? Data())
        let deadline = ContinuousClock.now + .seconds(timeout.tv_sec)
        try request.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let n = Darwin.send(fd, bytes.baseAddress!.advanced(by: sent), bytes.count - sent, 0)
                guard n > 0, ContinuousClock.now < deadline else { throw GemmaFailure.unavailable }
                sent += n
            }
        }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let read = Darwin.recv(fd, &buffer, buffer.count, 0)
            guard read >= 0, result.count + read <= 65536, ContinuousClock.now < deadline else {
                throw GemmaFailure.unavailable
            }
            if read == 0 { break }
            result.append(contentsOf: buffer.prefix(read))
        }
        guard result.starts(with: "HTTP/1.1 200 ".utf8),
              let boundary = result.range(of: Data("\r\n\r\n".utf8)) else { throw GemmaFailure.unavailable }
        return result[boundary.upperBound...]
    }
}
