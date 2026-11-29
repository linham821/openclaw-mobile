import Foundation
import LocalAuthentication
import Security

/// Keychain 封装：默认使用「仅本设备、解锁后可读」，
/// Passkey/令牌类数据可要求「当前生物识别集合」保护，指纹/面容变更即失效。
struct KeychainStore {
    enum Protection {
        /// 仅本设备，设备解锁后可读
        case deviceUnlocked
        /// 仅本设备，需生物识别或设备密码（用于 Passkey 会话）
        case biometricOrPasscode
        /// 仅本设备，必须当前生物识别集合（录入新面容后旧数据自动失效）
        case biometricCurrentSet
    }

    enum KeychainError: LocalizedError {
        case status(OSStatus)

        var errorDescription: String? {
            switch self {
            case .status(let code):
                let message = SecCopyErrorMessageString(code, nil) as String? ?? "未知错误"
                return "钥匙串操作失败（\(code)）：\(message)"
            }
        }
    }

    private let service: String

    init(service: String = "com.openclaw.mobile") {
        self.service = service
    }

    func save(_ data: Data, account: String, protection: Protection = .deviceUnlocked) throws {
        try? delete(account: account)

        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]

        if protection != .deviceUnlocked {
            var flags: SecAccessControlCreateFlags = [.userPresence]
            if protection == .biometricCurrentSet { flags = [.biometryCurrentSet] }
            if let access = SecAccessControlCreateWithFlags(
                nil,
                kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
                flags,
                nil
            ) {
                query[kSecAttrAccessControl as String] = access
                query.removeValue(forKey: kSecAttrAccessible as String)
            }
        }

        let status = SecItemAdd(query as CFDictionary, nil)
        if status != errSecSuccess {
            if status == errSecDuplicateItem {
                let update: [String: Any] = [kSecValueData as String: data]
                let match: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: service,
                    kSecAttrAccount as String: account,
                ]
                let updateStatus = SecItemUpdate(match as CFDictionary, update as CFDictionary)
                if updateStatus != errSecSuccess { throw KeychainError.status(updateStatus) }
                return
            }
            throw KeychainError.status(status)
        }
    }

    /// 只检查条目是否存在，不读内容；对受生物识别保护的条目也不会弹验证
    func contains(account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess
    }

    /// 读取内容。传入已验证的 LAContext 可让受生物识别保护的条目直接放行，不再二次弹窗。
    func read(account: String, context: LAContext? = nil) -> Data? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let context {
            query[kSecUseAuthenticationContext as String] = context
        }
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else { return nil }
        return item as? Data
    }

    func delete(account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.status(status)
        }
    }
}