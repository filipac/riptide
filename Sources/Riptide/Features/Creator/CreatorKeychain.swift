import Foundation
import Security

/// The remembered tracker list of the Create Torrent window. Private trackers' announce URLs contain the
/// passkey, so the list goes to the login Keychain instead of creator.json (and is never logged).
///
/// The bundle is signed ad hoc, so after a rebuild macOS may ask once whether Riptide may read the item.
/// Calls can block on that prompt: use them off the main thread.
enum CreatorKeychain {
    private static let service = "app.riptide.Riptide.creator"
    private static let account = "trackers"

    private static var item: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func load() -> String? {
        var query = item
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func save(_ text: String) -> Bool {
        let data = Data(text.utf8)
        let status = SecItemUpdate(item as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        var add = item
        add[kSecValueData as String] = data
        add[kSecAttrLabel as String] = "Riptide: trackers for new torrents"
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func delete() { SecItemDelete(item as CFDictionary) }
}
