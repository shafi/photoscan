import Foundation
import Security

/// User settings. The API key lives in the Keychain, never in UserDefaults.
final class AppSettings: ObservableObject {
    static let models = [
        ("claude-opus-5-6", "Claude Opus 5.6 (best)"),
        ("claude-sonnet-5-6", "Claude Sonnet 5.6 (cheaper)"),
        ("claude-haiku-5-5", "Claude Haiku 5.5 (cheapest)"),
    ]

    @Published var apiKey: String? {
        didSet { Keychain.set(apiKey, for: "anthropic-api-key") }
    }
    @Published var model: String {
        didSet { UserDefaults.standard.set(model, forKey: "model") }
    }
    @Published var removeGlare: Bool {
        didSet { UserDefaults.standard.set(removeGlare, forKey: "removeGlare") }
    }

    init() {
        apiKey = Keychain.get("anthropic-api-key")
        model = UserDefaults.standard.string(forKey: "model") ?? "claude-opus-5-6"
        removeGlare = UserDefaults.standard.object(forKey: "removeGlare") as? Bool ?? true
    }
}

enum Keychain {
    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "PhotoScan",
         kSecAttrAccount as String: key]
    }

    static func set(_ value: String?, for key: String) {
        SecItemDelete(query(key) as CFDictionary)
        guard let value, !value.isEmpty else { return }
        var q = query(key)
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }

    static func get(_ key: String) -> String? {
        var q = query(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
