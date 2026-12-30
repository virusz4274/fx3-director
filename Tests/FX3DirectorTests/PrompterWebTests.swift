import Foundation
import Network
import Testing
@testable import FX3Director

@Test func prompterWebUsesOnlyPrivateNetworkAddresses() throws {
    for ip in ["192.168.4.5", "172.16.0.1", "172.31.255.1", "10.8.2.3"] {
        let address = try #require(IPv4Address(ip))
        #expect(PrompterWeb.isPrivate(address))
    }
    for ip in ["0.0.0.0", "127.0.0.1", "169.254.1.1", "172.15.255.255", "172.32.0.0", "192.0.2.1"] {
        let address = try #require(IPv4Address(ip))
        #expect(!PrompterWeb.isPrivate(address))
    }
}

@MainActor private func readerURL(_ web: PrompterWeb) async throws -> URL {
    web.start()
    for _ in 0..<150 where web.url == nil { try await Task.sleep(for: .milliseconds(20)) }
    return try #require(web.url)
}

@MainActor @Test func prompterWebSessionIsReadOnlyExclusiveAndClearsOnEnd() async throws {
    let web = PrompterWeb(address: { .loopback })
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 4
    config.timeoutIntervalForResource = 10
    config.connectionProxyDictionary = [:]
    let client = URLSession(configuration: config)
    defer { web.stop(); client.invalidateAndCancel() }

    #expect(web.url == nil && !web.connected)
    let url = try await readerURL(web)
    #expect(url.host == "127.0.0.1" && web.qrCode != nil)
    let opening = PrompterFrame(id: "1", words: ["PrivateScript", "</script>", "🎤"], index: 0,
                                kind: "script", next: "", size: 64, mirrored: false, paused: true)
    web.publish(opening)
    let (html, response) = try await client.data(from: url)
    let shell = String(decoding: html, as: UTF8.self)
    #expect(!shell.contains("PrivateScript"))
    #expect((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Cache-Control") == "no-store")
    let marker = try #require(shell.range(of: "new EventSource('"))
    let path = String(shell[marker.upperBound...].prefix { $0 != "'" })
    #expect(path.hasPrefix("/events/"))
    var request = URLRequest(url: url.appendingPathComponent(path))
    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
    var invalid = request
    invalid.httpMethod = "POST"
    let (_, post) = try await client.data(for: invalid)
    #expect((post as? HTTPURLResponse)?.statusCode == 404)
    invalid = request
    invalid.setValue("https://example.org", forHTTPHeaderField: "Origin")
    let (_, crossOrigin) = try await client.data(for: invalid)
    #expect((crossOrigin as? HTTPURLResponse)?.statusCode == 404)
    #expect(!web.connected)

    let (bytes, _) = try await client.bytes(for: request)
    var lines = bytes.lines.makeAsyncIterator()
    func readFrame() async throws -> PrompterFrame? {
        while let line = try await lines.next() {
            if line.hasPrefix("data: {") {
                return try JSONDecoder().decode(PrompterFrame.self, from: Data(line.dropFirst(6).utf8))
            }
        }
        return nil
    }
    let first = try await readFrame()
    #expect(first == opening && web.connected)
    let (second, _) = try await client.data(for: request)
    let busy = String(decoding: second, as: UTF8.self)
    #expect(busy.contains("event: busy") && !busy.contains("PrivateScript"))
    let moved = PrompterFrame(id: opening.id, words: opening.words, index: 2, kind: "script", next: "",
                              size: 48, mirrored: true, paused: false)
    web.publish(moved)
    let next = try await readFrame()
    #expect(next == moved)

    bytes.task.cancel()
    for _ in 0..<100 where web.connected { try await Task.sleep(for: .milliseconds(20)) }
    #expect(!web.connected)
    web.publish(opening)
    let (reconnected, _) = try await client.bytes(for: request)
    lines = reconnected.lines.makeAsyncIterator()
    let resumed = try await readFrame()
    #expect(resumed == opening && web.connected)
    web.stop()
    #expect(web.url == nil && web.qrCode == nil && !web.connected)
    var cleared = false
    while let line = try await lines.next() {
        if line == "event: ended" { cleared = true; break }
    }
    #expect(cleared)

    let fresh = try await readerURL(web)
    web.publish(opening)
    request.url = fresh.appendingPathComponent(path)
    let (stale, _) = try await client.data(for: request)
    let ended = String(decoding: stale, as: UTF8.self)
    #expect(ended.contains("event: ended") && !ended.contains("PrivateScript"))
    #expect(!web.connected)
}
