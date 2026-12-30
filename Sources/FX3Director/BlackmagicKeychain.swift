import Foundation
import Security

protocol BlackmagicPasswordStore: Sendable {
    func password(for id: UUID) async throws -> String?
    func save(_ password: String, for id: UUID) async throws
    func remove(_ id: UUID) async throws
}

/// SecItem uses the local file-based keychain on macOS by default. This build
/// is signed ad hoc, so it cannot rely on a provisioned keychain access group.
/// Only the random ID of the saved phone appears in the account field.
actor BlackmagicKeychain: BlackmagicPasswordStore {
    private enum Failure: LocalizedError {
        case denied, unavailable, invalid

        var errorDescription: String? {
            switch self {
            case .denied: return "Keychain access was denied or cancelled."
            case .unavailable: return "The Keychain operation failed. Check that your keychain is unlocked."
            case .invalid: return "The Remote Camera password is unreadable. Enter it again."
            }
        }
    }

    private func query(for id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.saadsells.fx3director.blackmagic.remote",
            kSecAttrAccount as String: id.uuidString,
            kSecAttrSynchronizable as String: false
        ]
    }

    private func check(_ status: OSStatus) throws {
        switch status {
        case errSecSuccess: return
        case errSecAuthFailed, errSecUserCanceled, errSecInteractionNotAllowed, errSecInteractionRequired:
            throw Failure.denied
        default: throw Failure.unavailable
        }
    }

    func password(for id: UUID) async throws -> String? {
        try Task.checkCancellation()
        var search = query(for: id)
        search[kSecMatchLimit as String] = kSecMatchLimitOne
        search[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = result as? Data, let password = String(data: data, encoding: .utf8),
              !password.isEmpty else { throw Failure.invalid }
        return password
    }

    func save(_ password: String, for id: UUID) async throws {
        try Task.checkCancellation()
        guard !password.isEmpty else { throw Failure.invalid }
        let key = query(for: id)
        let data = Data(password.utf8)
        var item = key
        item[kSecAttrLabel as String] = "FX3 Director — Blackmagic Remote Camera"
        item[kSecValueData as String] = data
        // Replacements get a fresh account. Never overwrite a working secret.
        try check(SecItemAdd(item as CFDictionary, nil))
    }

    func remove(_ id: UUID) async throws {
        let status = SecItemDelete(query(for: id) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }
}
