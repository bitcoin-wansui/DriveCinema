import Foundation
import Security

enum KeychainStore {
    /// Derived from the bundle ID, so each fork keeps its own items and existing installs keep theirs.
    private static let service = (Bundle.main.bundleIdentifier ?? "DriveCinema") + ".local-configuration"
    /// The saved value, else the preset from Config/Local.xcconfig.
    static func read(_ key: String) -> String {
        let stored = readStored(key)
        return stored.isEmpty ? buildDefault(key) : stored
    }

    /// Only what was saved on this device; sync uses this so build-time presets never leave the device.
    static func readStored(_ key: String) -> String {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service, kSecAttrAccount as String: key,
                                    kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// Keys preset in Config/Local.xcconfig and carried in Info.plist; used until a value is saved in the app.
    private static let buildSettingKeys = ["tmdb": "DriveCinemaTMDBToken", "torrentclaw": "DriveCinemaTorrentClawKey"]
    static func buildDefault(_ key: String) -> String {
        guard let name = buildSettingKeys[key],
              let value = (Bundle.main.object(forInfoDictionaryKey: name) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.contains("$(") else { return "" }
        return value
    }

    static func write(_ value: String, key: String) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service, kSecAttrAccount as String: key]
        if value.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw error(status) }
            return
        }
        let data = Data(value.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let result = SecItemAdd(item as CFDictionary, nil)
            guard result == errSecSuccess else { throw error(result) }
        } else if status != errSecSuccess { throw error(status) }
    }
    private static func error(_ status: OSStatus) -> CinemaError {
        .configuration("无法保存到 Keychain（\(status)），请检查应用签名。")
    }
}
