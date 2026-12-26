import Foundation
import Security
import LocalAuthentication
import QuotaPeekCore

enum Keychain {
    enum SaveError: Error {
        case existingItemUpdateDenied(UsageError)
    }
    private static let service = "com.jamie.quotapeek.credentials"
    static func read(_ provider: Provider, interactive: Bool = false) throws -> String? {
        var query = base(provider)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        if !interactive {
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
        }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data, let key = String(data: data, encoding: .utf8) else {
            throw UsageError.unavailable(LocalizedText("无法读取钥匙串，请在设置中重新保存 Key"))
        }
        return key
    }
    static func save(_ key: String, for provider: Provider) throws {
        let query = base(provider)
        let attributes = [kSecValueData as String: Data(key.utf8)]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        let updatingExisting = status != errSecItemNotFound
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = Data(key.utf8)
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            if updatingExisting && (status == errSecAuthFailed || status == errSecInteractionNotAllowed || status == errSecUserCanceled) {
                throw SaveError.existingItemUpdateDenied(
                    .unavailable(LocalizedText("无法覆盖钥匙串中已有的 Key，请检查钥匙串权限或先移除原有 Key 后再保存"))
                )
            }
            throw UsageError.unavailable(LocalizedText("Key 未保存，请检查钥匙串是否已解锁"))
        }
    }
    static func remove(_ provider: Provider) throws {
        let status = SecItemDelete(base(provider) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw UsageError.unavailable(LocalizedText("无法移除钥匙串中的 Key")) }
    }
    private static func base(_ provider: Provider) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: provider.rawValue]
    }
}
