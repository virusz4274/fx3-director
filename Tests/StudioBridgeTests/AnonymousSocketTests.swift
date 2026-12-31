import Darwin
import Foundation
import Testing
@testable import StudioBridge

/// These checks use connected anonymous streams only: no bind, connect, socket
/// pathname, helper process, application settings or equipment is involved.
@Suite @MainActor struct AnonymousSocketTests {
    @MainActor private final class Pair {
        let stream: Socket
        let remote: Int32
        var peer: Peer?
        var drops = 0

        init() throws {
            var descriptors: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw StudioSocketError.unavailable
            }
            var transferred = false
            defer {
                if !transferred { Darwin.close(descriptors[0]); Darwin.close(descriptors[1]) }
            }
            var noSignal: Int32 = 1
            // MSG_DONTWAIT alone does not make a large send nonblocking on
            // every Darwin stream. Both ends must remain safe on the main actor.
            guard fcntl(descriptors[1], F_SETFD, FD_CLOEXEC) == 0,
                  fcntl(descriptors[1], F_SETFL, O_NONBLOCK) == 0,
                  setsockopt(descriptors[1], SOL_SOCKET, SO_NOSIGPIPE, &noSignal,
                             socklen_t(MemoryLayout.size(ofValue: noSignal))) == 0 else {
                throw StudioSocketError.unavailable
            }
            stream = try Socket(descriptors[0])
            remote = descriptors[1]
            transferred = true
        }

        deinit { Darwin.close(remote) }

        func start(executable: URL, request: @escaping @MainActor (Data) async -> Data) {
            let peer = Peer(stream) { [weak self] in
                guard let self, let peer = self.peer else { return }
                self.drops += 1
                peer.stop()
                self.peer = nil
            }
            self.peer = peer
            peer.start(endpoint: StudioEndpoint(directory: "", expectedExecutable: executable), request: request)
        }

        func stop() {
            peer?.stop()
            peer = nil
        }

        /// Small writes are queued before this actor can process a read event.
        func sendSmall(_ bytes: [UInt8]) throws {
            let sent = bytes.withUnsafeBytes { Darwin.send(remote, $0.baseAddress!, $0.count, MSG_DONTWAIT) }
            guard sent == bytes.count else { throw StudioSocketError.disconnected }
        }

        func sendAll(_ data: Data) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            var offset = 0
            while offset < data.count {
                let sent = data.withUnsafeBytes {
                    Darwin.send(remote, $0.baseAddress! + offset, $0.count - offset, MSG_DONTWAIT)
                }
                if sent > 0 { offset += sent; continue }
                if sent < 0 && errno == EINTR { continue }
                if sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    guard ContinuousClock.now < deadline else { throw StudioSocketError.timeout }
                    try await Task.sleep(for: .milliseconds(1))
                    continue
                }
                throw StudioSocketError.disconnected
            }
        }

        func receive(_ count: Int) async throws -> Data {
            let deadline = ContinuousClock.now + .seconds(10)
            var result = Data()
            result.reserveCapacity(count)
            var buffer = [UInt8](repeating: 0, count: min(count, 64 * 1024))
            while result.count < count {
                let received = recv(remote, &buffer, min(buffer.count, count - result.count), MSG_DONTWAIT)
                if received > 0 { result.append(contentsOf: buffer.prefix(received)); continue }
                if received < 0 && errno == EINTR { continue }
                if received < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    guard ContinuousClock.now < deadline else { throw StudioSocketError.timeout }
                    try await Task.sleep(for: .milliseconds(1))
                    continue
                }
                throw StudioSocketError.disconnected
            }
            return result
        }

        /// Distinguish unread kernel bytes from a partial frame buffered by Peer.
        var partialFrameBuffered: Bool {
            guard let peer, !peer.isHealthy else { return false }
            var event = pollfd(fd: stream.fd, events: Int16(POLLIN), revents: 0)
            return poll(&event, 1, 0) == 0
        }
    }

    private var executable: URL {
        get throws { try #require(Bundle.main.executableURL?.resolvingSymlinksInPath()) }
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        try #require(condition())
    }

    @Test func peerVerificationChecksTheConnectedProcessWithoutAPathname() throws {
        var descriptors: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
        defer { Darwin.close(descriptors[0]); Darwin.close(descriptors[1]) }

        let expected = StudioEndpoint(directory: "", expectedExecutable: try executable)
        let wrong = StudioEndpoint(directory: "", expectedExecutable: URL(fileURLWithPath: "/usr/bin/true"))

        try expected.verify(descriptors[0])
        try expected.verify(descriptors[1])
        #expect(throws: StudioSocketError.wrongPeer) { try wrong.verify(descriptors[0]) }
        #expect(throws: StudioSocketError.wrongPeer) { try wrong.verify(descriptors[1]) }
    }

    @Test func frameBoundsUseFourByteBigEndianLengths() throws {
        #expect(try Socket.frame(Data([42]), limit: Socket.requestLimit) == Data([0, 0, 0, 1, 42]))
        #expect(throws: StudioSocketError.invalidFrame) { try Socket.frame(Data(), limit: Socket.requestLimit) }
        #expect(throws: StudioSocketError.invalidFrame) {
            try Socket.frame(Data(count: Socket.requestLimit + 1), limit: Socket.requestLimit)
        }
        #expect(try Socket.length(Data([0, 8, 0, 0]), limit: Socket.requestLimit) == Socket.requestLimit)
        #expect(try Socket.length(Data([0, 64, 0, 0]), limit: Socket.responseLimit) == Socket.responseLimit)
        for header in [Data([0, 0, 0, 0]), Data([0, 8, 0, 1]), Data([255, 255, 255, 255])] {
            #expect(throws: StudioSocketError.invalidFrame) { try Socket.length(header, limit: Socket.requestLimit) }
        }
    }

    @Test func fragmentedFramesAreBufferedAndTheStreamCanBeReused() async throws {
        let pair = try Pair()
        defer { pair.stop() }
        var requests = [Data]()
        pair.start(executable: try executable) { data in requests.append(data); return Data([9, 8, 7]) }
        try await waitFor { pair.peer?.isHealthy == true }

        try pair.sendSmall([0, 0])
        #expect(pair.peer?.isHealthy == false) // Unread input is not a healthy idle stream.
        try await waitFor { pair.partialFrameBuffered }
        #expect(requests.isEmpty)
        try pair.sendSmall([0, 3, 65])
        try await waitFor { pair.partialFrameBuffered }
        #expect(requests.isEmpty)
        try pair.sendSmall([66, 67])
        #expect(try await pair.receive(7) == Data([0, 0, 0, 3, 9, 8, 7]))
        #expect(requests == [Data([65, 66, 67])])

        try await waitFor { pair.peer?.isHealthy == true }
        try pair.sendSmall([0, 0, 0, 1, 68])
        #expect(try await pair.receive(7) == Data([0, 0, 0, 3, 9, 8, 7]))
        #expect(requests == [Data([65, 66, 67]), Data([68])])
        #expect(pair.drops == 0)
    }

    @Test func invalidRequestLengthsAreDroppedBeforeDispatch() async throws {
        for header: [UInt8] in [[0, 0, 0, 0], [0, 8, 0, 1], [255, 255, 255, 255]] {
            let pair = try Pair()
            defer { pair.stop() }
            var calls = 0
            pair.start(executable: try executable) { data in calls += 1; return data }
            try await waitFor { pair.peer?.isHealthy == true }
            try pair.sendSmall(header)
            try await waitFor { pair.drops == 1 }
            #expect(calls == 0)
            var byte: UInt8 = 0
            #expect(recv(pair.remote, &byte, 1, MSG_DONTWAIT) == 0)
        }
    }

    @Test func unexpectedPeerIsDroppedBeforeAQueuedRequestIsDispatched() async throws {
        let pair = try Pair()
        defer { pair.stop() }
        var calls = 0
        pair.start(executable: URL(fileURLWithPath: "/usr/bin/true")) { data in calls += 1; return data }
        try pair.sendSmall([0, 0, 0, 1, 42])
        try await waitFor { pair.drops == 1 }
        #expect(calls == 0)
        var byte: UInt8 = 0
        #expect(recv(pair.remote, &byte, 1, MSG_DONTWAIT) == 0)
    }

    @Test func aSecondFrameCancelsTheInFlightRequest() async throws {
        let pair = try Pair()
        defer { pair.stop() }
        var requests = [Data](), cancelled = false
        pair.start(executable: try executable) { data in
            requests.append(data)
            do { try await Task.sleep(for: .seconds(10)) } catch { cancelled = true }
            return Data([99])
        }
        try await waitFor { pair.peer?.isHealthy == true }
        try pair.sendSmall([0, 0, 0, 1, 1])
        try await waitFor { requests.count == 1 }
        #expect(pair.peer?.isHealthy == true)
        try pair.sendSmall([0, 0, 0, 1, 2])
        try await waitFor { pair.drops == 1 && cancelled }
        #expect(requests == [Data([1])])
        var byte: UInt8 = 0
        #expect(recv(pair.remote, &byte, 1, MSG_DONTWAIT) == 0)
    }

    @Test func peerClosureCancelsTheInFlightRequest() async throws {
        let pair = try Pair()
        defer { pair.stop() }
        var calls = 0, cancelled = false
        pair.start(executable: try executable) { data in
            calls += 1
            do { try await Task.sleep(for: .seconds(10)) } catch { cancelled = true }
            return data
        }
        try await waitFor { pair.peer?.isHealthy == true }
        try pair.sendSmall([0, 0, 0, 1, 42])
        try await waitFor { calls == 1 }
        #expect(pair.peer?.isHealthy == true)
        try #require(shutdown(pair.remote, SHUT_RDWR) == 0)
        #expect(pair.peer?.isHealthy == false) // Before the main-actor disconnect callback.
        try await waitFor { pair.drops == 1 && cancelled }
        #expect(calls == 1)
    }

    @Test func maximumRequestAndResponseCrossTheAnonymousStream() async throws {
        let pair = try Pair()
        defer { pair.stop() }
        let request = Data(repeating: 0x35, count: Socket.requestLimit)
        let response = Data(repeating: 0xa7, count: Socket.responseLimit)
        var received = Data()
        pair.start(executable: try executable) { data in received = data; return response }
        try await waitFor { pair.peer?.isHealthy == true }
        try await pair.sendAll(Socket.frame(request, limit: Socket.requestLimit))
        let wire = try await pair.receive(Socket.responseLimit + 4)
        #expect(wire.prefix(4) == Data([0, 64, 0, 0]))
        #expect(wire.dropFirst(4) == response)
        #expect(received == request && pair.drops == 0)
    }

    @Test func emptyAndOversizedResponsesCloseThePeer() async throws {
        for count in [0, Socket.responseLimit + 1] {
            let pair = try Pair()
            defer { pair.stop() }
            var calls = 0
            pair.start(executable: try executable) { _ in calls += 1; return Data(count: count) }
            try await waitFor { pair.peer?.isHealthy == true }
            try pair.sendSmall([0, 0, 0, 1, 42])
            try await waitFor { pair.drops == 1 }
            #expect(calls == 1)
            var byte: UInt8 = 0
            #expect(recv(pair.remote, &byte, 1, MSG_DONTWAIT) == 0)
        }
    }

    #if DEBUG
    private func client(for pair: Pair) throws -> StudioSocketClient {
        try StudioSocketClient(anonymousStream: pair.stream, expectedExecutable: executable)
    }

    private func noReadableBytes(_ fd: Int32) -> Bool {
        var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return poll(&event, 1, 0) == 0
    }

    @Test func anonymousClientVerifiesThePeerAndCannotReconnectByPath() throws {
        let pair = try Pair()
        #expect(throws: StudioSocketError.wrongPeer) {
            try StudioSocketClient(anonymousStream: pair.stream, expectedExecutable: URL(fileURLWithPath: "/usr/bin/true"))
        }
        #expect(noReadableBytes(pair.remote))
        let client = try client(for: pair)
        client.close()
        #expect(throws: StudioSocketError.unavailable) { try client.request(Data([42])) }
        var byte: UInt8 = 0
        #expect(recv(pair.remote, &byte, 1, MSG_DONTWAIT) == 0)
    }

    @Test func anonymousClientAndPeerExchangeSuccessiveFrames() async throws {
        let pair = try Pair()
        let descriptor = dup(pair.remote)
        try #require(descriptor >= 0)
        let stream: Socket
        do { stream = try Socket(descriptor) } catch { Darwin.close(descriptor); throw error }
        let client = try StudioSocketClient(anonymousStream: stream, expectedExecutable: executable)
        defer { client.close(); pair.stop() }
        var requests = [Data]()
        pair.start(executable: try executable) { data in requests.append(data); return Data(data.reversed()) }
        try await waitFor { pair.peer?.isHealthy == true }

        let first = try await Task.detached { try client.request(Data([1, 2, 3])) }.value
        let second = try await Task.detached { try client.request(Data([4, 5])) }.value
        #expect(first == Data([3, 2, 1]) && second == Data([5, 4]))
        #expect(requests == [Data([1, 2, 3]), Data([4, 5])] && pair.drops == 0)
    }

    @Test func anonymousClientReadsFragmentedResponses() async throws {
        let pair = try Pair()
        let client = try client(for: pair)
        defer { client.close() }
        let pending = Task.detached { try client.request(Data([1, 2, 3])) }
        #expect(try await pair.receive(7) == Data([0, 0, 0, 3, 1, 2, 3]))
        try pair.sendSmall([0, 0])
        try await waitFor { noReadableBytes(pair.stream.fd) }
        try pair.sendSmall([0, 3, 8])
        try await waitFor { noReadableBytes(pair.stream.fd) }
        try pair.sendSmall([9, 10])
        #expect(try await pending.value == Data([8, 9, 10]))
    }

    @Test func anonymousClientEnforcesRequestLimitsBeforeSending() throws {
        let pair = try Pair()
        let client = try client(for: pair)
        defer { client.close() }
        #expect(throws: StudioSocketError.invalidFrame) { try client.request(Data()) }
        #expect(throws: StudioSocketError.invalidFrame) { try client.request(Data(count: Socket.requestLimit + 1)) }
        #expect(noReadableBytes(pair.remote))
    }

    @Test func anonymousClientRejectsInvalidResponseLengthsAndCloses() async throws {
        for header: [UInt8] in [[0, 0, 0, 0], [0, 64, 0, 1], [255, 255, 255, 255]] {
            let pair = try Pair()
            let client = try client(for: pair)
            defer { client.close() }
            let pending = Task.detached { try client.request(Data([42])) }
            #expect(try await pair.receive(5) == Data([0, 0, 0, 1, 42]))
            try pair.sendSmall(header)
            await #expect(throws: StudioSocketError.invalidFrame) { try await pending.value }
            var byte: UInt8 = 0
            #expect(recv(pair.remote, &byte, 1, MSG_DONTWAIT) == 0)
            #expect(throws: StudioSocketError.unavailable) { try client.request(Data([43])) }
        }
    }

    @Test func closingAnonymousClientInterruptsTheWaitingRequest() async throws {
        let pair = try Pair()
        let client = try client(for: pair)
        defer { client.close() }
        let pending = Task.detached { try client.request(Data([42])) }
        #expect(try await pair.receive(5) == Data([0, 0, 0, 1, 42]))
        client.close()
        await #expect(throws: StudioSocketError.disconnected) { try await pending.value }
        var byte: UInt8 = 0
        #expect(recv(pair.remote, &byte, 1, MSG_DONTWAIT) == 0)
        #expect(throws: StudioSocketError.unavailable) { try client.request(Data([43])) }
    }

    @Test func anonymousClientReportsPeerClosureWithoutPathFallback() async throws {
        let pair = try Pair()
        let client = try client(for: pair)
        defer { client.close() }
        let pending = Task.detached { try client.request(Data([42])) }
        #expect(try await pair.receive(5) == Data([0, 0, 0, 1, 42]))
        try #require(shutdown(pair.remote, SHUT_RDWR) == 0)
        await #expect(throws: StudioSocketError.disconnected) { try await pending.value }
        #expect(throws: StudioSocketError.unavailable) { try client.request(Data([43])) }
    }

    @Test func anonymousClientTransfersMaximumRequestAndResponse() async throws {
        let pair = try Pair()
        let client = try client(for: pair)
        defer { client.close() }
        let request = Data(repeating: 0x35, count: Socket.requestLimit)
        let response = Data(repeating: 0xa7, count: Socket.responseLimit)
        let pending = Task.detached { try client.request(request) }
        let wire = try await pair.receive(Socket.requestLimit + 4)
        #expect(wire.prefix(4) == Data([0, 8, 0, 0]) && wire.dropFirst(4) == request)
        try await pair.sendAll(Socket.frame(response, limit: Socket.responseLimit))
        #expect(try await pending.value == response)
    }
    #endif
}
