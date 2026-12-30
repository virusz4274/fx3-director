import Darwin
import Foundation
import Testing
@testable import FX3Director

/// Synthetic addresses only. None of these checks create a browser.
@MainActor struct BlackmagicConnectionViewTests {
    private func address(_ host: String, family: Int32 = AF_INET) -> Data {
        var socket = sockaddr_in()
        socket.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        socket.sin_family = sa_family_t(family)
        precondition(inet_pton(AF_INET, host, &socket.sin_addr) == 1)
        return withUnsafeBytes(of: socket) { Data($0) }
    }

    private func phone(_ host: String, name: String? = nil, port: Int = 2222) -> BlackmagicPhone? {
        BlackmagicPhone(address: address(host), port: port, name: name, model: "Phone")
    }

    @Test func acceptsOnlyPrivateIPv4OnTheRemoteCameraPort() {
        for host in ["10.1.2.3", "172.16.1.2", "172.31.1.2", "192.168.4.5"] {
            #expect(phone(host)?.host == host)
        }
        for host in ["0.0.0.0", "127.0.0.1", "169.254.0.1", "172.15.1.2", "172.32.1.2",
                     "192.169.4.5", "203.0.113.2", "224.0.0.1"] {
            #expect(phone(host) == nil)
        }
        #expect(phone("10.1.2.3", port: 4444) == nil)
        #expect(BlackmagicPhone(address: Data([1]), port: 2222, name: nil, model: nil) == nil)
        let other = address("10.1.2.3", family: AF_INET6)
        #expect(BlackmagicPhone(address: other, port: 2222, name: nil, model: nil) == nil)
    }

    @Test func groupsDuplicatesByAddressAndUsesReadableNames() throws {
        let first = try #require(phone("10.1.2.3", name: "Wide\nangle"))
        let alias = try #require(phone("10.1.2.3", name: "Wide angle (2)"))
        let second = try #require(phone("10.1.2.4", name: "Wide angle"))
        #expect(first.title == "Wide angle")
        #expect(BlackmagicPhone.unique([second, alias, first, first]) == [first, second])
        #expect(phone("10.1.2.3", name: UUID().uuidString)?.title == "Phone")
    }

    @Test func requiresExplicitCurrentSelectionAndClearsPreviousPassword() throws {
        let first = try #require(phone("10.1.2.3"))
        let second = try #require(phone("10.1.2.4"))
        let draft = BlackmagicConnectionDraft()
        #expect(draft.destination(in: [first]) == nil)
        draft.selection = first
        #expect(draft.destination(in: [first]) == nil)
        draft.password = "temporary"
        #expect(draft.destination(in: [first]) == first.host)
        #expect(draft.destination(in: [second]) == nil)
        draft.selection = second
        #expect(draft.password.isEmpty)
        draft.password = "another"
        draft.reset()
        #expect(draft.selection == nil)
        #expect(draft.password.isEmpty)
    }

    @Test func passwordBoundUsesUTF8BytesAndRejectsControlCharacters() throws {
        let first = try #require(phone("10.1.2.3"))
        let draft = BlackmagicConnectionDraft()
        draft.selection = first
        draft.password = String(repeating: "é", count: 128)
        #expect(draft.destination(in: [first]) == first.host)
        draft.password += "a"
        #expect(draft.destination(in: [first]) == nil)
        draft.password = "hello\nworld"
        #expect(draft.destination(in: [first]) == nil)
    }

    @Test func manualEntryWorksWithoutBonjourAndRejectsNonlocalTargets() {
        let draft = BlackmagicConnectionDraft()
        draft.manual = true
        for address in ["", "camera.local", "127.0.0.1", "203.0.113.1", "10.1.2.3:2222",
                        "http://10.1.2.3", "10.1.2.3\u{0}", "::1"] {
            draft.address = address
            draft.password = "temporary"
            #expect(draft.destination(in: []) == nil)
        }
        draft.address = "192.168.15.123"
        #expect(draft.password.isEmpty)
        draft.password = "temporary"
        #expect(draft.destination(in: []) == "192.168.15.123")
        draft.address = "192.168.15.124"
        #expect(draft.password.isEmpty)
        #expect(draft.destination(in: []) == nil)
        draft.reset()
        #expect(draft.address.isEmpty)
    }

    @Test func modeChangeForgetsTheOtherMethodAndCredentials() throws {
        let phone = try #require(phone("10.1.2.3"))
        let draft = BlackmagicConnectionDraft()
        draft.selection = phone
        draft.password = "temporary"
        draft.manual = true
        #expect(draft.selection == nil)
        #expect(draft.password.isEmpty)
        draft.password = "another"
        #expect(draft.destination(in: [phone]) == nil)
        draft.address = "10.1.2.4"
        draft.password = "another"
        #expect(draft.destination(in: [phone]) == "10.1.2.4")
        draft.manual = false
        #expect(draft.password.isEmpty)
        #expect(draft.address.isEmpty)
        #expect(draft.host(in: [phone]) == nil)
    }
}
