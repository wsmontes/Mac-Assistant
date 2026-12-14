import Foundation
import Security

/// One-time move of data from the app's previous name (Whisper Mac).
enum Migration {
    private static let oldBundleID = "com.wsmontes.whisper-mac"
    private static let oldService = "com.wsmontes.whisper-mac"
    private static let doneKey = "migratedFromWhisperMac"

    static func run() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKey) else { return }
        defer { defaults.set(true, forKey: doneKey) }

        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let old = support.appendingPathComponent("WhisperMac", isDirectory: true)
        let new = support.appendingPathComponent("MacAssistant", isDirectory: true)
        if fm.fileExists(atPath: old.path), !fm.fileExists(atPath: new.path) {
            try? fm.moveItem(at: old, to: new)
        }

        if let previous = defaults.persistentDomain(forName: oldBundleID) {
            for (key, value) in previous where defaults.object(forKey: key) == nil { defaults.set(value, forKey: key) }
        }

        for account in KeychainStore.Account.allCases {
            let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: oldService,
                                        kSecAttrAccount as String: account.rawValue, kSecReturnData as String: true]
            var item: CFTypeRef?
            if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
               let value = String(data: data, encoding: .utf8), !KeychainStore.has(account) {
                KeychainStore.save(value, for: account)
                SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: oldService,
                               kSecAttrAccount as String: account.rawValue] as CFDictionary)
            }
        }
    }
}
