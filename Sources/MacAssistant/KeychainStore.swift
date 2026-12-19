import Foundation
import Security

/// API keys live in the macOS Keychain, never in preferences or files.
enum KeychainStore {
    static let service = Bundle.main.bundleIdentifier ?? "com.wsmontes.mac-assistant"

    enum Account: String, CaseIterable, Identifiable {
        case openai, anthropic, deepseek, transcription, telegram
        var id: String { rawValue }
        var title: String {
            switch self {
            case .openai: "OpenAI"
            case .anthropic: "Anthropic (Claude)"
            case .deepseek: "DeepSeek"
            case .telegram: "Telegram"
            case .transcription: String(localized: "Transcription API")
            }
        }
        /// Environment variable OMP reads for this provider.
        var environmentName: String? {
            switch self {
            case .openai: "OPENAI_API_KEY"
            case .anthropic: "ANTHROPIC_API_KEY"
            case .deepseek: "DEEPSEEK_API_KEY"
            case .transcription, .telegram: nil
            }
        }
    }

    private static func query(_ account: Account) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account.rawValue]
    }

    static func read(_ account: Account) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func has(_ account: Account) -> Bool { read(account) != nil }

    @discardableResult
    static func save(_ value: String, for account: Account) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        SecItemDelete(query(account) as CFDictionary)
        var q = query(account)
        q[kSecValueData as String] = Data(trimmed.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    static func delete(_ account: Account) { SecItemDelete(query(account) as CFDictionary) }
}
