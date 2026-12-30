import AppKit
import Combine
import CoreImage.CIFilterBuiltins
import Network

/// A reader exists only while the presenter is sharing. All listener, stream
/// and presentation state is serialized on the main actor.
@MainActor final class PrompterWeb: ObservableObject {
    @Published private(set) var url: URL?
    @Published private(set) var qrCode: NSImage?
    @Published private(set) var status = "Sharing off"
    @Published private(set) var connected = false

    private let address: () -> IPv4Address?
    private var session: UUID?
    private var listener: NWListener?
    private var host: IPv4Address?
    private var port: NWEndpoint.Port = .any
    private var timer: Task<Void, Never>?
    private var pending = [ObjectIdentifier: NWConnection]()
    private var display: NWConnection?
    private var current: PrompterFrame?

    init(address: @escaping () -> IPv4Address? = PrompterWeb.localAddress) {
        self.address = address
    }

    deinit {
        timer?.cancel()
        listener?.cancel()
        display?.cancel()
        for connection in pending.values { connection.cancel() }
    }

    func start() {
        guard session == nil else { return }
        session = UUID()
        checkAddress()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self else { return }
                self.checkAddress()
                self.send("event: ping\ndata: 1\n\n")
            }
        }
    }

    func publish(_ frame: PrompterFrame) {
        guard session != nil, current != frame else { return }
        current = frame
        sendCurrent()
    }

    func stop() {
        timer?.cancel()
        timer = nil
        session = nil
        current = nil
        port = .any
        closeListener(ending: true)
        status = "Sharing off"
    }

    private func checkAddress() {
        let address = address()
        if address == host, listener != nil { return }
        if listener != nil { closeListener(ending: false) }
        guard let address, address == .loopback || Self.isPrivate(address) else {
            let message = "Join a private Wi-Fi or Ethernet network to share."
            if status != message { status = message }
            return
        }

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionDropTime = 4
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.acceptLocalOnly = true
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(address), port: port)
        if address == .loopback { parameters.requiredInterfaceType = .loopback }
        do {
            let server = try NWListener(using: parameters)
            listener = server
            host = address
            status = "Starting browser display…"
            server.stateUpdateHandler = { [weak self, weak server] state in
                Task { @MainActor in
                    guard let self, let server, self.listener === server else { return }
                    switch state {
                    case .ready:
                        guard let port = server.port,
                              let link = URL(string: "http://\(address):\(port.rawValue)/") else { return }
                        self.port = port
                        self.qrCode = Self.qr(link)
                        self.url = link
                        self.status = "Waiting for display"
                    case .waiting, .failed:
                        self.closeListener(ending: false)
                        self.port = .any
                        self.status = "Check the local network and Local Network permission."
                    default: break
                    }
                }
            }
            server.newConnectionHandler = { [weak self, weak server] connection in
                Task { @MainActor in
                    guard let self, let server, self.listener === server else {
                        connection.cancel()
                        return
                    }
                    self.accept(connection)
                }
            }
            server.start(queue: .main)
        } catch {
            port = .any
            status = "Could not start sharing. Retrying…"
        }
    }

    private func closeListener(ending: Bool) {
        listener?.cancel()
        listener = nil
        host = nil
        url = nil
        qrCode = nil
        for connection in pending.values { connection.cancel() }
        pending.removeAll()
        if let display {
            if ending {
                Self.finish(display, "event: ended\ndata: 1\n\n")
            } else {
                display.cancel()
            }
            self.display = nil
        }
        if connected { connected = false }
    }

    private func accept(_ connection: NWConnection) {
        guard pending.count < 12 else { connection.cancel(); return }
        let key = ObjectIdentifier(connection)
        pending[key] = connection
        connection.start(queue: .main)
        read(connection, header: Data())
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self, weak connection] in
            guard let self, let connection, self.pending.removeValue(forKey: key) != nil else { return }
            connection.cancel()
        }
    }

    private func read(_ connection: NWConnection, header: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192 - header.count) {
            [weak self, weak connection] data, _, complete, error in
            Task { @MainActor in
                guard let self, let connection else { return }
                let key = ObjectIdentifier(connection)
                guard self.pending[key] != nil else { return }
                let bytes = header + (data ?? Data())
                if error == nil, let end = bytes.range(of: Data("\r\n\r\n".utf8)) {
                    self.pending[key] = nil
                    self.respond(connection, request: String(decoding: bytes[..<end.lowerBound], as: UTF8.self))
                } else if complete || error != nil || bytes.count >= 8192 {
                    self.pending[key] = nil
                    connection.cancel()
                } else {
                    self.read(connection, header: bytes)
                }
            }
        }
    }

    // Two GET routes only. The shell has no script. The first event stream
    // receives the current section and all position changes until disconnect.
    private func respond(_ connection: NWConnection, request: String) {
        let lines = request.components(separatedBy: "\r\n")
        let headers = lines.dropFirst().compactMap { line -> (String, String)? in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            return (line[..<colon].lowercased(), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }
        let hosts = headers.filter { $0.0 == "host" }.map(\.1)
        let origins = headers.filter { $0.0 == "origin" }.map(\.1)
        let base = "HTTP/1.1 200 OK\r\nCache-Control: no-store\r\nConnection: close\r\nX-Content-Type-Options: nosniff\r\n"
        let stream = base + "Content-Type: text/event-stream; charset=utf-8\r\n\r\n"
        let missing = "HTTP/1.1 404 Not Found\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"
        let parts = lines[0].split(separator: " ")
        guard let host, let session, parts.count == 3, parts[0] == "GET",
              hosts == ["\(host):\(port.rawValue)"], origins.allSatisfy({ $0 == "http://" + hosts[0] })
        else { return Self.finish(connection, missing) }

        if parts[1] == "/" {
            let page = PrompterWebPage.html(session: session)
            let policy = "default-src 'none'; connect-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; frame-ancestors 'none'"
            Self.finish(connection, base + "Content-Security-Policy: \(policy)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(page.utf8.count)\r\n\r\n" + page)
            return
        }

        guard parts[1].hasPrefix("/events/"), headers.contains(where: { $0 == ("accept", "text/event-stream") })
        else { return Self.finish(connection, missing) }
        guard parts[1] == "/events/\(session.uuidString)" else {
            return Self.finish(connection, stream + "event: ended\ndata: 1\n\n")
        }
        guard display == nil else {
            return Self.finish(connection, stream + "event: busy\ndata: 1\n\n")
        }
        display = connection
        send(stream + "retry: 800\n\n")
        sendCurrent()
        status = "Display connected"
        connected = true
        // The reader never sends playback commands or additional requests.
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self, weak connection] _, _, _, _ in
            Task { @MainActor in self?.lost(connection) }
        }
    }

    private func lost(_ connection: NWConnection?) {
        guard let connection, display === connection else { return }
        connection.cancel()
        display = nil
        status = "Display disconnected. Waiting for a browser…"
        connected = false
    }

    private func sendCurrent() {
        guard display != nil, let current, let data = try? JSONEncoder().encode(current) else { return }
        send("data: \(String(decoding: data, as: UTF8.self))\n\n")
    }

    private func send(_ message: String) {
        guard let display else { return }
        display.send(content: Data(message.utf8), completion: .contentProcessed { [weak self, weak display] error in
            guard error != nil else { return }
            Task { @MainActor in self?.lost(display) }
        })
    }

    private static func finish(_ connection: NWConnection, _ message: String) {
        connection.send(content: Data(message.utf8), contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
    }

    private static func qr(_ url: URL) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        guard let image = filter.outputImage else { return nil }
        let extent = image.extent.insetBy(dx: -4, dy: -4)
        let padded = image.composited(over: CIImage(color: .white).cropped(to: extent))
        let scaled = padded.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let bitmap = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: bitmap, size: .zero)
    }

    // Only physical Wi-Fi / Ethernet with a private IPv4 address. Never
    // advertise a loopback, tunnel, peer-to-peer or public-facing address.
    nonisolated static func localAddress() -> IPv4Address? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var cursor = list
        while let entry = cursor?.pointee {
            cursor = entry.ifa_next
            guard let address = entry.ifa_addr, address.pointee.sa_family == AF_INET,
                  String(cString: entry.ifa_name).hasPrefix("en"),
                  entry.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING) else { continue }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            guard let host = IPv4Address(withUnsafeBytes(of: ip.s_addr) { Data($0) }) else { continue }
            if isPrivate(host) { return host }
        }
        return nil
    }

    nonisolated static func isPrivate(_ address: IPv4Address) -> Bool {
        let bytes = address.rawValue
        return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1])) ||
            (bytes[0] == 192 && bytes[1] == 168)
    }
}
