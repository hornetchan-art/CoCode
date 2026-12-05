import Foundation
#if canImport(Security)
import Security
#endif

/// Secrets (API key, server passwords, the SSH private key) live in the
/// iOS Keychain, readable only by this app on this device.
enum Keychain {
    private static let service = "CoCode"
    #if !canImport(Security)
    // Linux test builds only: an in-memory store.
    nonisolated(unsafe) private static var memory: [String: Data] = [:]
    #endif

    static func set(_ data: Data?, for account: String) {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        guard let data else { return }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
        #else
        memory[account] = data
        #endif
    }

    static func data(for account: String) -> Data? {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
        #else
        return memory[account]
        #endif
    }

    static func string(for account: String) -> String? {
        data(for: account).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func setString(_ value: String?, for account: String) {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        set(trimmed.flatMap { $0.isEmpty ? nil : Data($0.utf8) }, for: account)
    }
}
