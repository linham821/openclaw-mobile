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

    /// -34018 errSecMissingEntitlement：未签名/自签安装（CI 模拟器构建、侧载过的包）拿不到钥匙串权限。
    /// 命中时退回「本地加密文件」存储，保证登录与解锁流程不中断；正常签名的设备不会走到这里。
    private static let missingEntitlement: OSStatus = -34018

    init(service: String = "com.openclaw.mobile") {
        self.service = service
    }

    private func fallbackURL(account: String) -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = base.appendingPathComponent("secure-store/\(service)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = account.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? account
        return dir.appendingPathComponent(name)
    }

    private func writeFallback(_ data: Data, account: String) {
        guard let url = fallbackURL(account: account) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtection])
        DiagnosticLog.shared.warning("钥匙串不可用（-34018），已退回本地加密文件存储")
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
            if status == Self.missingEntitlement {
                writeFallback(data, account: account)
                return
            }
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
        if status == Self.missingEntitlement {
            guard let url = fallbackURL(account: account) else { return nil }
            return try? Data(contentsOf: url)
        }
        guard status == errSecSuccess else { return nil }
        return item as? Data
    }

    func delete(account: String) throws {
        if let url = fallbackURL(account: account) {
            try? FileManager.default.removeItem(at: url)
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        // 没有钥匙串权限时删除也会报 -34018，文件已清掉即可
        guard status == errSecSuccess || status == errSecItemNotFound || status == Self.missingEntitlement else {
            throw KeychainError.status(status)
        }
    }
}