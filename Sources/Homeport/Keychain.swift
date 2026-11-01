import Foundation
import Security

/// The one secret Homeport keeps: the bearer token for a future local model.
/// It lives in the login keychain as a generic password under this bundle's
/// identity, never in policy.json, so the policy file can be copied, diffed
/// and backed up without carrying a credential. Nothing reads it yet; the
/// settings page and the `policy` subcommand only store, replace and remove
/// it, and report whether one is present (an attributes-only query, which
/// never prompts).
enum Keychain {
    static let service = "dev.homeport.bridge.local-model"
    static let account = "bearer-token"

    /// Swapped in tests so the suite never touches a real keychain.
    static var backend: KeychainBackend = SecurityKeychain()

    static func setToken(_ token: String) throws { try backend.set(token, service: service, account: account) }
    static func deleteToken() throws { try backend.delete(service: service, account: account) }
    static func hasToken() -> Bool { backend.exists(service: service, account: account) }
}

protocol KeychainBackend {
    func set(_ secret: String, service: String, account: String) throws
    func delete(service: String, account: String) throws
    func exists(service: String, account: String) -> Bool
}

/// In-memory stand-in for tests.
final class MemoryKeychain: KeychainBackend {
    private var items: [String: String] = [:]
    func set(_ secret: String, service: String, account: String) throws { items[service + "/" + account] = secret }
    func delete(service: String, account: String) throws { items.removeValue(forKey: service + "/" + account) }
    func exists(service: String, account: String) -> Bool { items[service + "/" + account] != nil }
}

struct SecurityKeychain: KeychainBackend {
    private func query(_ service: String, _ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    func set(_ secret: String, service: String, account: String) throws {
        let data = Data(secret.utf8)
        let update: [String: Any] = [kSecValueData as String: data]
        var status = SecItemUpdate(query(service, account) as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query(service, account)
            add[kSecValueData as String] = data
            add[kSecAttrLabel as String] = "Homeport local model token"
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw ToolError("Keychain refused the token (OSStatus \(status)).") }
    }

    func delete(service: String, account: String) throws {
        let status = SecItemDelete(query(service, account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ToolError("Keychain could not remove the token (OSStatus \(status)).")
        }
    }

    func exists(service: String, account: String) -> Bool {
        var q = query(service, account)
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess
    }
}
