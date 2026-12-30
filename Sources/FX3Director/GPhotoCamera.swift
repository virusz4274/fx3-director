import Foundation
import Darwin

/// A separate, optional, read-only provider. The standard app has no dependency
/// on a system libgphoto2 or on any third-party plugin path.
@MainActor final class GPhotoCamera: TetherCamera {
    nonisolated static var configured: CameraSource? {
        guard !CommandLine.arguments.contains("--demo"), !CommandLine.arguments.contains("--selftest") else { return nil }
        let rig = Rig.mine
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/StudioGPhoto")
        guard let model = rig.gphotoModel, let port = rig.gphotoPort,
              valid(model: model, port: port), FileManager.default.isExecutableFile(atPath: helper.path)
        else { return nil }
        let provider = TetherModel(name: model,
            setup: "Experimental settings read over USB. Opening the camera may change its remote mode. Close other camera clients first.",
            make: { GPhotoCamera(model: model, port: port, client: GPhotoPipe(helper: helper)) },
            usesUSB: true, refreshInterval: .seconds(3))
        return CameraSource(id: "gphoto", name: model + " (gPhoto)", model: provider,
                            advice: "USB settings are read only. Never assume preview or card recording is available.")
    }

    nonisolated static func valid(model: String, port: String) -> Bool {
        guard !model.isEmpty, model.utf8.count < 128, !model.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !model.uppercased().contains("FX3"), !model.uppercased().contains("X-S20"),
              port.hasPrefix("usb:"), port.count <= 32 else { return false }
        let address = port.dropFirst(4).split(separator: ",", omittingEmptySubsequences: false)
        return address.count == 2 && address.allSatisfy { part in
            !part.isEmpty && part.utf8.allSatisfy { (48...57).contains($0) }
        }
    }

    private let model: String
    private let port: String
    private let client: any GPhotoChannel
    private let session = UUID().uuidString
    private var sequence = 0
    private var active = false

    init(model: String, port: String, client: any GPhotoChannel) {
        self.model = model
        self.port = port
        self.client = client
    }

    private func request(_ action: String, arguments: [String] = []) async throws -> [String] {
        sequence += 1
        let header = ["1", session, String(sequence)]
        let reply = try await client.exchange((header + [action] + arguments).joined(separator: "\t"))
        let parts = reply.components(separatedBy: "\t")
        guard parts.count >= 4, Array(parts.prefix(3)) == header else { throw GPhotoFailure.invalid }
        switch parts[3] {
        case "ok": return Array(parts.dropFirst(4))
        case "busy": throw GPhotoFailure.busy
        case "missing": throw GPhotoFailure.missing
        default: throw GPhotoFailure.unsupported
        }
    }

    func open() async throws {
        guard !active, Self.valid(model: model, port: port) else { throw GPhotoFailure.invalid }
        let response = try await request("open", arguments: [model, port])
        guard response == [model, port] else { throw GPhotoFailure.invalid }
        active = true
    }

    func readings() async throws -> [CameraReadout] {
        guard active else { throw GPhotoFailure.unavailable }
        let fields = try await request("read")
        let titles = ["iso": "ISO", "aperture": "Aperture", "shutter": "Shutter", "whiteBalance": "White balance"]
        var seen = Set<String>()
        let rows = try fields.map { field -> CameraReadout in
            let pair = field.split(separator: "=", maxSplits: 1)
            guard pair.count == 2, let title = titles[String(pair[0])], seen.insert(String(pair[0])).inserted,
                  pair[1].utf8.count <= 96, !pair[1].unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else { throw GPhotoFailure.invalid }
            return .init(id: String(pair[0]), title: title, value: String(pair[1]))
        }
        guard !rows.isEmpty else { throw GPhotoFailure.unsupported }
        return rows
    }

    func close() async throws {
        var failure: Error?
        if active {
            active = false
            do { _ = try await request("close") } catch { failure = error }
        }
        try await client.finish()
        if let failure { throw failure }
    }
}

enum GPhotoFailure: LocalizedError {
    case unavailable, invalid, busy, missing, unsupported, timeout
    var errorDescription: String? {
        switch self {
        case .unavailable: return "The camera helper or its libgphoto2 modules are unavailable."
        case .invalid: return "The camera helper returned an unexpected response. Check the USB selection."
        case .busy: return "Another client owns this camera. Close the other USB session and reconnect."
        case .missing: return "Exactly one camera must match the configured model and USB address."
        case .unsupported: return "The camera did not provide compatible settings. Check the camera mode."
        case .timeout: return "The camera helper timed out. Check the camera before reconnecting."
        }
    }
}

protocol GPhotoChannel: Sendable {
    func exchange(_ line: String) async throws -> String
    func finish() async throws
}

/// One owned child and one request at a time. Blocking pipe I/O runs only on
/// this serial worker, bounded in both time and bytes.
private final class GPhotoPipe: GPhotoChannel, @unchecked Sendable {
    private let queue = DispatchQueue(label: "studio.gphoto")
    private let helper: URL
    private let child = Process()
    private let input = Pipe(), output = Pipe()
    private var started = false

    init(helper: URL) { self.helper = helper }

    func exchange(_ line: String) async throws -> String {
        try await withCheckedThrowingContinuation { reply in
            queue.async {
                do { reply.resume(returning: try self.transact(line)) }
                catch { reply.resume(throwing: error) }
            }
        }
    }

    private func transact(_ line: String) throws -> String {
        let writeFD = input.fileHandleForWriting.fileDescriptor
        let readFD = output.fileHandleForReading.fileDescriptor
        guard line.utf8.count < 480 else { throw GPhotoFailure.invalid }
        if !started {
            child.executableURL = helper
            child.standardInput = input
            child.standardOutput = output
            child.standardError = FileHandle.nullDevice
            child.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin"]
            guard fcntl(writeFD, F_SETNOSIGPIPE, 1) != -1,
                  fcntl(writeFD, F_SETFL, O_NONBLOCK) != -1,
                  fcntl(readFD, F_SETFL, O_NONBLOCK) != -1 else { throw GPhotoFailure.unavailable }
            do { try child.run() } catch { throw GPhotoFailure.unavailable }
            started = true
        }
        let message = Array((line + "\n").utf8)
        guard child.isRunning, Darwin.write(writeFD, message, message.count) == message.count
        else { throw GPhotoFailure.unavailable }
        let deadline = ContinuousClock.now + .seconds(8)
        var fd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
        var data = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 1024)
        while ContinuousClock.now < deadline {
            let n = poll(&fd, 1, 100)
            if n == 0 || (n < 0 && errno == EINTR) { continue }
            guard n > 0 else { throw GPhotoFailure.unavailable }
            let count = Darwin.read(readFD, &chunk, chunk.count)
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count > 0 else { throw GPhotoFailure.unavailable }
            data.append(contentsOf: chunk.prefix(count))
            guard data.count <= 1024 else { throw GPhotoFailure.invalid }
            if let end = data.firstIndex(of: 10) {
                guard end == data.count - 1, let text = String(bytes: data[..<end], encoding: .utf8)
                else { throw GPhotoFailure.invalid }
                return text
            }
        }
        throw GPhotoFailure.timeout
    }

    func finish() async throws {
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            queue.async {
                guard self.started else { reply.resume(); return }
                try? self.input.fileHandleForWriting.close()
                let deadline = ContinuousClock.now + .seconds(1)
                while self.child.isRunning && ContinuousClock.now < deadline { usleep(10_000) }
                if self.child.isRunning {
                    self.child.terminate()
                    let stopped = ContinuousClock.now + .seconds(1)
                    while self.child.isRunning && ContinuousClock.now < stopped { usleep(10_000) }
                }
                try? self.output.fileHandleForReading.close()
                if self.child.isRunning { reply.resume(throwing: GPhotoFailure.timeout) }
                else { reply.resume() }
            }
        }
    }
}
