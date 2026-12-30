import Foundation
import JavaScriptCore
import Network
import Testing
@testable import FX3Director

/// Run the actual page with a synthetic cue card, event streams and clock.
/// Closed streams retain their handlers so we can deliver stale callbacks.
private func exerciseReader(_ scenario: String) throws {
    let page = PrompterWebPage.html(session: UUID())
    let start = try #require(page.range(of: "<script>"))
    let end = try #require(page.range(of: "</script>"))
    let context = try #require(JSContext())
    let result = context.evaluateScript("""
    'use strict';
    const events = {}, nodes = {}, sources = [];
    const element = id => nodes[id] ??= {
      style: {setProperty() {}}, classList: {toggle() {}}, replaceChildren() {}
    };
    const window = {addEventListener(type, fn) { events[type] = fn; }};
    const document = {hidden: false, addEventListener: window.addEventListener,
                      querySelector: element, getElementById: element};
    class EventSource {
      constructor() { sources.push(this); }
      addEventListener(type, fn) { this[type] = fn; }
      close() { this.closed = true; }
      cue(word) {
        const data = JSON.stringify({id: word, words: [word], next: 'Next', kind: 'cue', size: 32});
        this.onmessage({data});
      }
    }
    let clock = 0, pending, watchdog;
    Date.now = () => clock;
    function setTimeout(fn) { pending = fn; return fn; }
    function clearTimeout(id) { if (pending === id) pending = null; }
    function setInterval(fn) { watchdog = fn; }
    function tick(ms) {
      clock += ms;
      const fn = pending;
      pending = null;
      if (fn) fn();
      watchdog();
    }
    function hide(value) { document.hidden = value; events.visibilitychange(); }
    function blank() { return nodes.main.hidden && !nodes.cue.textContent && !nodes.next.textContent; }
    function expect(ok, reason) { if (!ok) throw new Error(reason); }
    \(page[start.upperBound..<end.lowerBound])
    \(scenario)
    true;
    """)
    let failure = context.exception?.toString() ?? "Browser scenario did not finish."
    #expect(result?.toBool() == true, "\(failure)")
}

@Test func prompterBrowserSuspendsUntilVisibleAndIgnoresOldCallbacks() throws {
    try exerciseReader("""
    const old = sources[0];
    old.cue('First');
    hide(true);
    expect(old.closed && blank(), 'hidden reader retained the cue or connection');
    old.cue('Stale');
    tick(7000);
    expect(blank() && sources.length === 1, 'hidden reader resumed');
    events.pagehide();
    hide(false);
    expect(sources.length === 1, 'page restored before pageshow');
    events.pageshow();
    hide(false);
    expect(blank() && sources.length === 2, 'return must wait for one fresh stream');
    const live = sources[1];
    live.cue('Second');
    old.cue('Stale'); old.onerror(); old.ended();
    expect(!live.closed && nodes.cue.textContent === 'Second', 'retired stream changed the reader');
    live.ended();
    events.pagehide(); events.pageshow(); hide(true); hide(false); tick(7000);
    expect(blank() && sources.length === 2 && nodes.notice.textContent === 'Prompter ended', 'ended reader reopened');
    """)
}

@Test func prompterBrowserHoldsBriefLossButClearsStaleOrBusyReader() throws {
    try exerciseReader("""
    const first = sources[0];
    first.cue('Hold');
    first.onerror();
    tick(900);
    expect(first.closed && nodes.cue.textContent === 'Hold', 'brief loss lost the phrase');
    first.ping();
    tick(5100);
    expect(blank() && sources.length === 3, 'stale ping kept old text alive');
    sources[2].cue('Fresh');
    sources[2].onerror();
    tick(900);
    sources[3].busy();
    expect(blank() && nodes.notice.textContent === 'Display in use', 'busy reader showed private text');
    expect(pending, 'previous reader was not given time to reclaim a closing connection');
    for (let i = 0; i < 10 && pending; i++) { tick(900); sources.at(-1).busy(); }
    expect(!pending && sources.at(-1).closed, 'busy reader never stopped retrying');
    """)
}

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
