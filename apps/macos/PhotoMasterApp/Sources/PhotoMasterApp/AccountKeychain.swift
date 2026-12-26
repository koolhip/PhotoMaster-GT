import Foundation
import Security

/// Keep only the rotating refresh credential and its owner on disk.
struct SavedLogin: Codable, Sendable, Equatable {
    let userID: UUID
    let token: String
}

/// Older builds also read "session". A cancelled or interrupted login must
/// never be visible there, even when Keychain deletion fails or the app exits.
enum LoginSlot: String, Sendable { case session, provisional }

protocol LoginStore: Sendable {
    func read(_ slot: LoginSlot) async throws -> SavedLogin?
    func write(_ login: SavedLogin, to slot: LoginSlot) async throws
    func remove(ifMatching login: SavedLogin, from slot: LoginSlot) async throws
}

/// Keychain operations can block on macOS. Serialize them outside the UI actor.
actor AccountKeychain: LoginStore {
    private let service: String

    init(reference: String) {
        service = "com.photomaster.desktop.auth." + reference
    }

    private func query(_ slot: LoginSlot) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: slot.rawValue,
         kSecAttrSynchronizable as String: false]
    }

    func read(_ slot: LoginSlot = .session) throws -> SavedLogin? {
        var lookup = query(slot)
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data,
              let login = try? JSONDecoder().decode(SavedLogin.self, from: data),
              !login.token.isEmpty else { throw AccountError.storage }
        return login
    }

    func write(_ login: SavedLogin, to slot: LoginSlot = .session) throws {
        let query = self.query(slot)
        let values: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(login),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let status = SecItemAdd(query.merging(values) { _, new in new } as CFDictionary, nil)
        if status == errSecSuccess { return }
        guard status == errSecDuplicateItem,
              SecItemUpdate(query as CFDictionary, values as CFDictionary) == errSecSuccess
        else { throw AccountError.storage }
    }

    func remove(ifMatching login: SavedLogin, from slot: LoginSlot = .session) throws {
        guard try read(slot) == login else { return }
        let result = SecItemDelete(query(slot) as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw AccountError.storage }
    }
}
