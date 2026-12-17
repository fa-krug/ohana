import Foundation
import Security

/// The device's API token, in the Keychain (never synced: each device pairs on its own), and the
/// connection the share extensions read (`SharedConnection`). The items go to the access group
/// `$(AppIdentifierPrefix)de.fa-krug.Ohana` (the first of `keychain-access-groups` in the app's
/// and the extensions' entitlements), so the app and its extensions see the same items.
/// Uses the data protection keychain; an unsigned development build of the Mac app has no
/// entitlement for it, and falls back to the login keychain. The Notification Service Extension
/// reads the push key (`PushKey`) from it too.
nonisolated enum Keychain {
    private static let service = "de.fa-krug.Ohana"

    /// Whether the value is stored. One that is there is changed in place: an extension reading at that
    /// moment finds the old or the new one, and a failure leaves the old one.
    @discardableResult
    static func save(_ value: String, for account: String) -> Bool {
        let status = save(value, for: account, dataProtection: true)
        guard status == errSecMissingEntitlement else { return status == errSecSuccess }
        return save(value, for: account, dataProtection: false) == errSecSuccess
    }

    private static func save(_ value: String, for account: String, dataProtection: Bool) -> OSStatus {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: dataProtection
        ]
        let new: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            // leuchtfeuer:ignore mobsfscan:ios_keychain_weak_accessibility_value read while the device is locked
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        let status = SecItemUpdate(query as CFDictionary, new as CFDictionary)
        guard status == errSecItemNotFound else { return status }
        query.merge(new) { $1 }
        return SecItemAdd(query as CFDictionary, nil)
    }

    /// What reading an item came to: not there is something else than not readable (before the first
    /// unlock, a Keychain in trouble).
    enum Reading: Equatable, Sendable {
        case value(String)
        case missing
        case unreadable
    }

    static func read(_ account: String) -> Reading {
        let (protected, value) = read(account, dataProtection: true)
        if let value { return .value(value) }
        // Without the entitlement (an unsigned build) only the login keychain counts.
        guard protected == errSecItemNotFound || protected == errSecMissingEntitlement else { return .unreadable }
        let (login, other) = read(account, dataProtection: false)
        if let other { return .value(other) }
        return login == errSecItemNotFound ? .missing : .unreadable
    }

    static func load(_ account: String) -> String? {
        read(account, dataProtection: true).1 ?? read(account, dataProtection: false).1
    }

    private static func read(_ account: String, dataProtection: Bool) -> (OSStatus, String?) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseDataProtectionKeychain as String: dataProtection
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return (status, nil) }
        return (status, String(data: data, encoding: .utf8))
    }

    static func delete(_ account: String) {
        for dataProtection in [true, false] {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecUseDataProtectionKeychain as String: dataProtection
            ]
            SecItemDelete(query as CFDictionary)
        }
    }
}
