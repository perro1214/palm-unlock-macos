import Foundation
import Security

enum KeychainAccessStatus: Equatable {
    case notConfigured
    case ready
    case needsApproval
}

enum KeychainStoreError: Error {
    case writeFailed(OSStatus)
    case readFailed(OSStatus)
    case interactionRequired
    case notFound
}

final class KeychainStore {
    private let service = "local.zyoumyaku.PalmUnlock.escrow"
    private let account = "login.password.v1"

    func hasPassword() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        return status == errSecSuccess
    }

    /// Checks whether the stored password can be read silently (without popping a macOS ACL dialog).
    /// Safe to call at startup and before starting lock-screen scanning.
    func checkAccessStatus() -> KeychainAccessStatus {
        guard hasPassword() else { return .notConfigured }
        do {
            _ = try loadPassword(allowUI: false)
            return .ready
        } catch KeychainStoreError.notFound {
            return .notConfigured
        } catch {
            return .needsApproval
        }
    }

    func savePassword(_ password: String) throws {
        guard let data = password.data(using: .utf8), !data.isEmpty else {
            throw KeychainStoreError.writeFailed(errSecParam)
        }
        deletePassword()
        let attrs: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrLabel as String: "PalmUnlock Login Password",
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrSynchronizable as String: false,
            kSecValueData as String: data
        ]
        let status = SecItemAdd(attrs as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainStoreError.writeFailed(status)
        }
    }

    /// Reads the stored password.
    /// - Parameter allowUI: Pass `false` on the lock screen so macOS NEVER pops a modal Keychain
    ///   permission dialog behind the lock screen. Pass `true` only on the unlocked desktop when
    ///   explicitly authorizing Keychain access ("Always Allow").
    func loadPassword(allowUI: Bool) throws -> String {
        if !allowUI {
            _ = palm_kc_set_ui_allowed(false)
        }
        defer {
            if !allowUI {
                _ = palm_kc_set_ui_allowed(true)
            }
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound {
            throw KeychainStoreError.notFound
        }
        if status == errSecInteractionNotAllowed || status == errSecAuthFailed {
            throw KeychainStoreError.interactionRequired
        }
        guard status == errSecSuccess, let data = out as? Data,
              let str = String(data: data, encoding: .utf8) else {
            throw KeychainStoreError.readFailed(status)
        }
        return str
    }

    func deletePassword() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
