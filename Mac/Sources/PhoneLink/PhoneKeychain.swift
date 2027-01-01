// Not in the private app's Release build: see PhoneListener.swift.
#if os(macOS) && (DEBUG || FLEET_PUBLIC)
import Foundation
import Security

/// The one file that touches the Keychain for PhoneLink (PhoneLinkTests checks that). The vault is one generic password
/// in this Mac's default keychain, the login one unless someone changed it. iCloud never syncs it, and only this app reads
/// it without macOS asking.
///
/// The data-protection keychain would also pin the item to this device, but it refuses an app without a keychain
/// entitlement (-34018), and Fleet has none. So a copy of the whole login keychain, such as a move to a new Mac, carries
/// the vault along. It holds this Mac's private key and the hashes of the phones' keys, never a phone's key.
struct PhoneKeychain: PhoneVaultStore {
    struct Failure: Error, Equatable { let status: OSStatus }

    /// Fleet Dev keeps its own, so trying it out never touches the installed app's phones.
    var service = (Bundle.main.bundleIdentifier ?? "fleet") + ".phones"

    /// The item in the default keychain and no other. Unsaid, macOS takes the first match in any keychain it searches, so a
    /// copy in a restored one could bring back a phone that was removed. The call is deprecated and has no successor.
    func item() throws -> [CFString: Any] {
        var keychain: SecKeychain?
        let status = SecKeychainCopyDefault(&keychain)
        guard status == errSecSuccess, let keychain else { throw Failure(status: status) }
        return [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "vault", kSecAttrSynchronizable: false,
                kSecUseKeychain: keychain, kSecMatchSearchList: [keychain]]
    }

    func load() throws -> PhoneVault? {
        var query = try item()
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = found as? Data else { throw Failure(status: status) }
        return try JSONDecoder().decode(PhoneVault.self, from: data)
    }

    func save(_ vault: PhoneVault?) throws {
        let item = try item()
        guard let vault else {
            let status = SecItemDelete(item as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
            return
        }
        let value: [CFString: Any] = [kSecValueData: try JSONEncoder().encode(vault), kSecAttrLabel: "Fleet's paired iPhones"]
        var status = SecItemUpdate(item as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(item.merging(value) { $1 } as CFDictionary, nil) }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }
}
#endif
