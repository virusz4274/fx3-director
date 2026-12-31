import Darwin
import Foundation
import StudioBridge

struct MCPOptions {
    var demo = false
    var check = false
    var label = "other"
    private(set) var selfTestEndpoint: StudioSelfTestEndpoint?

    init?(_ arguments: [String]) {
        var iterator = arguments.makeIterator()
        var selfTestPath: String?
        while let flag = iterator.next() {
            switch flag {
            case "--demo" where !demo: demo = true
            case "--check" where !check: check = true
            case "--label" where label == "other":
                guard let name = iterator.next(), ["codex", "claude"].contains(name) else { return nil }
                label = name
            case "--self-test-socket" where selfTestPath == nil:
                guard let path = iterator.next() else { return nil }
                selfTestPath = path
            default: return nil
            }
        }
        if let selfTestPath {
            guard demo, let endpoint = try? StudioSelfTestEndpoint(validatingSocketPath: selfTestPath),
                  (try? endpoint.validateSocket()) != nil else { return nil }
            selfTestEndpoint = endpoint
        }
    }
}

/// Bound a message before attempting to decode UTF-8 or JSON. Discard the
/// entire remainder of an oversized frame so its tail can never become a call.
struct MCPInput {
    static let limit = 256 * 1024
    private var line = Data()
    private var oversized = false

    mutating func feed(_ bytes: Data, receive: (Data?) -> Void) {
        var start = bytes.startIndex
        while start < bytes.endIndex {
            let end = bytes[start...].firstIndex(of: 10) ?? bytes.endIndex
            if line.count + end - start > Self.limit { oversized = true }
            if !oversized { line.append(bytes[start..<end]) }
            if end == bytes.endIndex { break }
            if oversized || !line.isEmpty { receive(oversized ? nil : line) }
            line.removeAll(keepingCapacity: true)
            oversized = false
            start = end + 1
        }
    }
}

@main enum StudioMCP {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args == ["--version"] {
            print("StudioMCP \(MCPServer.version)")
            return
        }
        guard let options = MCPOptions(args) else {
            fputs("Usage: StudioMCP [--demo] [--label codex|claude] [--check] or StudioMCP --version\n", stderr)
            exit(64)
        }
        let socket: StudioSocketClient
        if let endpoint = options.selfTestEndpoint {
            // An invalid test endpoint is fatal; it must never fall back to the
            // user's ordinary demo or live socket.
            guard let isolated = try? StudioSocketClient(demo: options.demo, testEndpoint: endpoint) else { exit(64) }
            socket = isolated
        } else {
            socket = StudioSocketClient(demo: options.demo)
        }
        if options.check {
            let request = try? MCPServer.encode(tool: "_health", args: [:], label: options.label)
            let data = request.flatMap { try? socket.request($0) }
            socket.close()
            guard let data, let reply = try? JSONSerialization.jsonObject(with: data) as? JSONObject,
                  (reply["result"] as? JSONObject)?["healthy"] as? Bool == true,
                  (reply["result"] as? JSONObject)?["demo"] as? Bool == options.demo,
                  reply["error"] as? Bool == false else { exit(1) }
            return
        }
        let server = MCPServer(label: options.label, demo: options.demo, request: socket.request,
                               disconnect: socket.close) { data in
            do { try FileHandle.standardOutput.write(contentsOf: data) }
            catch { exit(1) }
        }
        defer { server.stop() }
        var input = MCPInput()
        var bytes = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = Darwin.read(STDIN_FILENO, &bytes, bytes.count)
            if count == -1 && errno == EINTR { continue }
            guard count > 0 else { return }
            autoreleasepool { input.feed(Data(bytes.prefix(count)), receive: server.receive) }
        }
    }
}
