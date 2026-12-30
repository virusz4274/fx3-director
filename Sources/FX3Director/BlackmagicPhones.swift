import Foundation
import Combine

/// Only these fields are written to preferences. Each Keychain item has an
/// independent local identifier, never a mutable address or display name.
struct SavedBlackmagicPhone: Codable, Identifiable, Hashable {
    let id: UUID
    let host: String
    let title: String
    let remoteID: UUID

    static func displayName(_ raw: String) -> String {
        let text = raw.components(separatedBy: .controlCharacters).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "Blackmagic Camera" : String(text.prefix(64)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

@MainActor final class BlackmagicPhones: ObservableObject {
    private static let key = "studio.blackmagic.phones.v1"
    private let defaults: UserDefaults?
    private let passwords: any BlackmagicPasswordStore
    let makeChannel: () -> (any BlackmagicChannel)?
    @Published private(set) var saved: [SavedBlackmagicPhone] = []
    @Published private(set) var storageProblem: String?
    @Published var notice: String?
    @Published var working = false
    @Published var editing: SavedBlackmagicPhone?

    // This is the last actual peer, which can differ from the first saved row
    // when the user connected once or another phone was paired more recently.
    struct Peer {
        let host: String
        let remoteID: UUID?
        let savedID: UUID?
    }
    var peer: Peer?
    // Keep a failed attempt selected without treating it as the verified peer.
    var requestedID: UUID?
    var lookup: Task<Void, Never>?
    private var pendingWrite: Task<Void, Never>?

    func finishSaving() async {
        await pendingWrite?.value
    }

    init(defaults: UserDefaults? = nil, passwords: any BlackmagicPasswordStore = BlackmagicKeychain(),
         makeChannel: @escaping () -> (any BlackmagicChannel)? = {
             guard let runtime = BlackmagicRuntime.locate() else { return nil }
             return BlackmagicPipe(python: runtime.python, script: runtime.script)
         }) {
        self.defaults = defaults
        self.passwords = passwords
        self.makeChannel = makeChannel
        guard let defaults, defaults.object(forKey: Self.key) != nil else { return }
        guard let data = defaults.data(forKey: Self.key),
              let list = try? JSONDecoder().decode([SavedBlackmagicPhone].self, from: data),
              Set(list.map(\.id)).count == list.count, Set(list.map(\.remoteID)).count == list.count,
              Set(list.map(\.host)).count == list.count,
              list.allSatisfy({ BlackmagicCamera.localHost($0.host) &&
                  $0.title == SavedBlackmagicPhone.displayName($0.title) && $0.remoteID != UUID.zeroPhoneID }) else {
            storageProblem = "Couldn’t read the saved phones. The list is unchanged. Connect Once is still available."
            return
        }
        saved = list
    }

    private func current() -> Bool {
        guard let defaults, storageProblem == nil else { return false }
        let raw = defaults.object(forKey: Self.key)
        if raw == nil && saved.isEmpty { return true }
        if let data = raw as? Data, (try? JSONDecoder().decode([SavedBlackmagicPhone].self, from: data)) == saved { return true }
        storageProblem = "Saved phones changed elsewhere. Reopen the app to load the latest addresses."
        return false
    }

    private func commit(_ list: [SavedBlackmagicPhone]) -> Bool {
        guard let defaults, current(), let data = try? JSONEncoder().encode(list) else { return false }
        defaults.set(data, forKey: Self.key)
        saved = list
        return true
    }

    func password(for phone: SavedBlackmagicPhone) async -> String? {
        guard current(), saved.contains(phone) else { return nil }
        do {
            if let password = try await passwords.password(for: phone.id),
               !Task.isCancelled, current(), saved.contains(phone) { return password }
        } catch { }
        guard !Task.isCancelled, storageProblem == nil else { return nil }
        notice = "Couldn’t read this password from Keychain. Enter the Remote Camera password to reconnect."
        return nil
    }

    /// The caller has already checked the paired ID and the initial phone readings.
    func paired(host: String, title: String, remoteID: UUID?, password: String, remember: Bool,
                reusing savedPhone: SavedBlackmagicPhone?) {
        requestedID = nil
        peer = Peer(host: host, remoteID: remoteID, savedID: savedPhone?.id)
        if let savedPhone {
            if saved.first != savedPhone, saved.contains(savedPhone) {
                _ = commit([savedPhone] + saved.filter { $0 != savedPhone })
            }
            notice = nil
            return
        }
        guard remember else { notice = nil; return }
        guard let remoteID, remoteID != UUID.zeroPhoneID else {
            notice = "This phone didn’t report an identifier, so its password wasn’t saved."
            return
        }
        guard current() else { notice = storageProblem; return }
        let existing = saved.first { $0.remoteID == remoteID }
        guard !saved.contains(where: { $0.host == host && $0.remoteID != remoteID }) else {
            notice = "Phone not saved. A different saved phone uses this address. Check Saved phones."
            return
        }
        // Stage the password in a new account. An interrupted or stale update
        // must leave the previous entry usable until the new row is committed.
        let phone = SavedBlackmagicPhone(id: UUID(), host: host,
                                         title: SavedBlackmagicPhone.displayName(title), remoteID: remoteID)
        working = true
        notice = "Saving phone in Keychain…"
        pendingWrite = Task {
            defer { pendingWrite = nil; working = false }
            do {
                try await passwords.save(password, for: phone.id)
            } catch {
                notice = "Couldn’t save the password in Keychain. Check Keychain access and try again."
                return
            }
            guard commit([phone] + saved.filter { $0.remoteID != remoteID }) else {
                notice = "The phone list changed. Reopen the app and check Saved phones."
                do { try await passwords.remove(phone.id) }
                catch { notice = "Phone not saved. Couldn’t remove its new password from Keychain." }
                return
            }
            peer = Peer(host: host, remoteID: remoteID, savedID: phone.id)
            notice = "\(phone.title) saved on this Mac. Password saved in Keychain."
            if let existing {
                do { try await passwords.remove(existing.id) }
                catch { notice = "Phone updated. Keychain still has a copy of the previous password." }
            }
        }
    }

    func forget(_ phone: SavedBlackmagicPhone) {
        guard !working, current(), saved.contains(phone) else { return }
        working = true
        pendingWrite = Task {
            defer { pendingWrite = nil; working = false }
            do {
                try await passwords.remove(phone.id)
                guard commit(saved.filter { $0.id != phone.id }) else { return }
                if requestedID == phone.id { requestedID = nil }
                if peer?.savedID == phone.id { peer = nil }
                if editing == phone { editing = nil }
                notice = "Removed the saved phone and its Keychain password from this Mac."
            } catch {
                notice = "Couldn’t remove the Keychain password. The saved phone is still listed."
            }
        }
    }
}

private extension UUID {
    static let zeroPhoneID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
}

extension Camera {
    var savedPhones: [SavedBlackmagicPhone] { phones.saved }
    var phoneStorageProblem: String? { phones.storageProblem }
    var phoneNotice: String? { phones.notice }
    var phoneWorking: Bool { phones.working }
    var phoneToEdit: SavedBlackmagicPhone? { phones.editing }

    var retryPhone: SavedBlackmagicPhone? {
        guard isPhone, !simulatedOnly, phoneStorageProblem == nil else { return nil }
        if !recordingUnknown, let requested = phones.requestedID {
            return savedPhones.first { $0.id == requested }
        }
        if let peer = phones.peer { return savedPhones.first { $0.id == peer.savedID } }
        return recordingUnknown ? nil : savedPhones.first
    }

    private var canPair: Bool {
        isPhone && !simulatedOnly && !busy && !recording && !phoneWorking && tether.phase == .idle
    }

    func choosePhone() {
        guard canPair else { return }
        phoneError = nil
        phones.notice = nil
        phones.editing = recordingUnknown ? retryPhone : nil
        showPhoneConnection = true
    }

    func forgetPhone(_ phone: SavedBlackmagicPhone) {
        guard canPair, !recordingUnknown else { return }
        phones.forget(phone)
    }

    func reconnectPhone(_ phone: SavedBlackmagicPhone) {
        guard canPair, savedPhones.contains(phone), !recordingUnknown || retryPhone == phone else { return }
        let session = tether.sessionID
        phones.requestedID = phone.id
        phoneError = nil
        phones.notice = nil
        phones.editing = nil
        phones.working = true
        phones.lookup = Task { [weak self, phones] in
            let password = await phones.password(for: phone)
            phones.lookup = nil
            phones.working = false
            guard let self, !Task.isCancelled, self.canPair, self.tether.sessionID == session else { return }
            guard let password else {
                if phones.storageProblem == nil { phones.editing = phone }
                self.showPhoneConnection = true
                return
            }
            self.showPhoneConnection = false
            self.openPhone(host: phone.host, password: password, title: phone.title,
                           remember: false, expectedID: phone.remoteID, reusing: phone)
        }
    }

    func connectPhone(host: String, password: String, title: String, remember: Bool,
                      replacing phone: SavedBlackmagicPhone?) {
        guard canPair, phone.map(savedPhones.contains) ?? true else { return }
        var expectedID = phone?.remoteID
        if recordingUnknown, let peer = phones.peer {
            guard (peer.remoteID != nil || peer.host == host),
                  phone == nil || phone?.remoteID == peer.remoteID else {
                phoneError = "Check recording on the original phone and reconnect to that phone."
                return
            }
            expectedID = peer.remoteID
        }
        phones.requestedID = phone?.id
        openPhone(host: host, password: password, title: title, remember: remember,
                  expectedID: expectedID, reusing: nil)
    }

    private func openPhone(host: String, password: String, title: String, remember: Bool,
                           expectedID: UUID?, reusing phone: SavedBlackmagicPhone?) {
        guard BlackmagicCamera.localHost(host), (1...256).contains(password.utf8.count),
              password.rangeOfCharacter(from: .controlCharacters) == nil else {
            phoneError = "Check the local address and Remote Camera password."
            return
        }
        guard let channel = phones.makeChannel() else {
            phoneError = "The Blackmagic Camera helper is unavailable. Check the local installation and rebuild the app."
            return
        }
        phoneError = nil
        phones.notice = nil
        phones.editing = nil
        let adapter = BlackmagicCamera(host: host, password: password, client: channel, expectedID: expectedID) {
            [weak self] remoteID, verifiedPassword in
            guard let self, self.isPhone else { return }
            guard self.tether.phase == .connecting else {
                // Even when closing, the tether may still observe a running take.
                self.phones.peer = .init(host: host, remoteID: remoteID, savedID: phone?.id)
                return
            }
            self.phones.paired(host: host, title: title, remoteID: remoteID, password: verifiedPassword,
                               remember: remember, reusing: phone)
        }
        tether.connect(.phone(adapter), demo: false, preview: wantsLiveView)
    }
}
