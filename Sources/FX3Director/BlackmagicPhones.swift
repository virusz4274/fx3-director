import Foundation
import Combine

/// Phone details shown in the picker. Passwords stay out of the view model.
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
    /// Save the phone and its plain-text password in one preferences write.
    /// Older entries have only the phone details until the next Save & Connect.
    private struct Entry: Codable {
        let phone: SavedBlackmagicPhone
        let password: String?
    }
    private static let key = "studio.blackmagic.phones.v2"
    private static let legacyKey = "studio.blackmagic.phones.v1"
    private let defaults: UserDefaults?
    private var snapshot: Data?
    let makeChannel: () -> (any BlackmagicChannel)?
    @Published private var entries: [Entry] = []
    var saved: [SavedBlackmagicPhone] { entries.map(\.phone) }
    @Published private(set) var storageProblem: String?
    @Published var notice: String?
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

    init(defaults: UserDefaults? = nil,
         makeChannel: @escaping () -> (any BlackmagicChannel)? = {
             guard let runtime = BlackmagicRuntime.locate() else { return nil }
             return BlackmagicPipe(python: runtime.python, script: runtime.script)
         }) {
        self.defaults = defaults
        self.makeChannel = makeChannel
        guard let defaults else { return }
        let legacy = defaults.object(forKey: Self.key) == nil
        guard let raw = defaults.object(forKey: legacy ? Self.legacyKey : Self.key) else { return }
        guard let data = raw as? Data, let stored = Self.decode(data, legacy: legacy) else {
            storageProblem = "Couldn’t read the saved phones. The list is unchanged. Connect Once is still available."
            return
        }
        snapshot = data
        entries = stored
    }

    private static func decode(_ data: Data, legacy: Bool) -> [Entry]? {
        let decoder = JSONDecoder()
        let stored: [Entry]
        do {
            if legacy {
                stored = try decoder.decode([SavedBlackmagicPhone].self, from: data).map { Entry(phone: $0, password: nil) }
            } else {
                stored = try decoder.decode([Entry].self, from: data)
            }
        } catch { return nil }
        let phones = stored.map(\.phone)
        guard Set(phones.map(\.id)).count == phones.count, Set(phones.map(\.remoteID)).count == phones.count,
              Set(phones.map(\.host)).count == phones.count,
              phones.allSatisfy({ BlackmagicCamera.localHost($0.host) &&
                  $0.title == SavedBlackmagicPhone.displayName($0.title) && $0.remoteID != UUID.zeroPhoneID })
        else { return nil }
        return stored
    }

    private func current() -> Bool {
        guard let defaults, storageProblem == nil else { return false }
        let raw = defaults.object(forKey: Self.key) ?? defaults.object(forKey: Self.legacyKey)
        if raw == nil && snapshot == nil { return true }
        if let data = raw as? Data, data == snapshot { return true }
        storageProblem = "Saved phones changed elsewhere. Reopen the app to load the latest addresses."
        return false
    }

    private func commit(_ list: [Entry]) -> Bool {
        guard let defaults, current() else { return false }
        guard let data = try? JSONEncoder().encode(list) else {
            storageProblem = "Couldn’t save the phone list on this Mac."
            return false
        }
        defaults.set(data, forKey: Self.key)
        guard defaults.data(forKey: Self.key) == data else {
            storageProblem = "Couldn’t verify the phone list on this Mac. Reopen the app and check Saved phones."
            return false
        }
        if let snapshot, defaults.data(forKey: Self.legacyKey) == snapshot {
            defaults.removeObject(forKey: Self.legacyKey)
        }
        snapshot = data
        entries = list
        return true
    }

    func password(for phone: SavedBlackmagicPhone) -> String? {
        guard current(), let entry = entries.first(where: { $0.phone == phone }) else { return nil }
        guard let password = entry.password, BlackmagicCamera.validPassword(password) else {
            notice = "Enter this phone’s Remote Camera password once and choose Save & Connect to remember it."
            return nil
        }
        return password
    }

    /// The caller has already checked the paired ID and the initial phone readings.
    func paired(host: String, title: String, remoteID: UUID?, password: String, remember: Bool,
                reusing savedPhone: SavedBlackmagicPhone?) {
        requestedID = nil
        peer = Peer(host: host, remoteID: remoteID, savedID: savedPhone?.id)
        if let savedPhone {
            if let index = entries.firstIndex(where: { $0.phone == savedPhone }), index != 0 {
                var reordered = entries
                let lastUsed = reordered.remove(at: index)
                reordered.insert(lastUsed, at: 0)
                guard commit(reordered) else { notice = storageProblem; return }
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
        let phone = SavedBlackmagicPhone(id: existing?.id ?? UUID(), host: host,
                                         title: SavedBlackmagicPhone.displayName(title), remoteID: remoteID)
        let entry = Entry(phone: phone, password: password)
        guard commit([entry] + entries.filter { $0.phone.remoteID != remoteID }) else {
            notice = storageProblem
            return
        }
        peer = Peer(host: host, remoteID: remoteID, savedID: phone.id)
        notice = "\(phone.title) and its password are saved on this Mac."
    }

    func forget(_ phone: SavedBlackmagicPhone) {
        guard saved.contains(phone), commit(entries.filter { $0.phone != phone }) else { return }
        if requestedID == phone.id { requestedID = nil }
        if peer?.savedID == phone.id { peer = nil }
        if editing == phone { editing = nil }
        notice = "Removed the phone and its password from app settings."
    }
}

private extension UUID {
    static let zeroPhoneID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
}

extension Camera {
    var savedPhones: [SavedBlackmagicPhone] { phones.saved }
    var phoneStorageProblem: String? { phones.storageProblem }
    var phoneNotice: String? { phones.notice }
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
        isPhone && !simulatedOnly && !busy && !recording && tether.phase == .idle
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
        phones.requestedID = phone.id
        phoneError = nil
        phones.notice = nil
        phones.editing = nil
        guard let password = phones.password(for: phone) else {
            if phones.storageProblem == nil { phones.editing = phone }
            showPhoneConnection = true
            return
        }
        showPhoneConnection = false
        openPhone(host: phone.host, password: password, title: phone.title,
                  remember: false, expectedID: phone.remoteID, reusing: phone)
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
        guard BlackmagicCamera.localHost(host), BlackmagicCamera.validPassword(password) else {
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
