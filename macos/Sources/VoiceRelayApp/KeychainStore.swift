import Foundation
import Security
import VoiceRelayCore

/// Generic-password Keychain storage: service "voice-relay", account = the name passed in.
struct KeychainStore: KeyStore {
    private let service = "voice-relay"

    struct KeychainError: Error { let status: OSStatus }

    private func query(_ name: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: name,
        ]
    }

    func get(_ name: String) -> String? {
        var q = query(name)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func set(_ name: String, _ value: String?) throws {
        let delStatus = SecItemDelete(query(name) as CFDictionary)
        guard let value else {
            if delStatus != errSecSuccess && delStatus != errSecItemNotFound {
                throw KeychainError(status: delStatus)
            }
            return
        }
        var q = query(name)
        q[kSecValueData as String] = Data(value.utf8)
        let status = SecItemAdd(q as CFDictionary, nil)
        if status != errSecSuccess { throw KeychainError(status: status) }
    }
}
