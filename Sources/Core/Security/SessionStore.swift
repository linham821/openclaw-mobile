import Foundation

/// 登录后的会话：Passkey 设备会话 + 换来的网关令牌。
/// 注意：网关 Bearer Token 等价于 operator 权限，绝不能写日志或明文落盘。
struct AuthSession: Codable, Equatable {
    enum Method: String, Codable {
        case passkey
        case localUnlock
        case manualToken

        var title: String {
            switch self {
            case .passkey: return "Passkey"
            case .localUnlock: return "设备解锁"
            case .manualToken: return "手动令牌"
            }
        }
    }

    var method: Method
    var deviceID: String
    var sessionToken: String?
    var refreshToken: String?
    var gatewayToken: String
    var expiresAt: Date?
    var updatedAt: Date

    var isExpired: Bool {
        guard let expiresAt else { return false }
        return expiresAt.timeIntervalSinceNow < 30
    }

    /// 会话是否需要刷新（提前 5 分钟）
    var needsRefresh: Bool {
        guard let expiresAt else { return false }
        return expiresAt.timeIntervalSinceNow < 300
    }
}

/// 会话持久化：整个对象用 Keychain 加密存储，开启鉴权时要求生物识别保护。
struct SessionStore {
    private let keychain: KeychainStore
    private let sessionAccount = "auth.session"
    private let gatewayTokenAccount = "gateway.token"
    private let tailnetKeyAccount = "tailnet.authkey"
    private let deviceIDAccount = "device.id"

    init(keychain: KeychainStore = KeychainStore()) {
        self.keychain = keychain
    }

    func loadSession() -> AuthSession? {
        guard let data = keychain.read(account: sessionAccount) else { return nil }
        return try? JSONDecoder().decode(AuthSession.self, from: data)
    }

    func saveSession(_ session: AuthSession, requireBiometrics: Bool) throws {
        let data = try JSONEncoder().encode(session)
        let protection: KeychainStore.Protection = requireBiometrics ? .biometricCurrentSet : .deviceUnlocked
        try keychain.save(data, account: sessionAccount, protection: protection)
        try keychain.save(Data(session.gatewayToken.utf8), account: gatewayTokenAccount, protection: protection)
    }

    func clearSession() {
        try? keychain.delete(account: sessionAccount)
        try? keychain.delete(account: gatewayTokenAccount)
    }

    // MARK: 手动令牌模式

    func saveGatewayToken(_ token: String, requireBiometrics: Bool) throws {
        try keychain.save(
            Data(token.utf8),
            account: gatewayTokenAccount,
            protection: requireBiometrics ? .biometricCurrentSet : .deviceUnlocked
        )
    }

    func loadGatewayToken() -> String? {
        guard let data = keychain.read(account: gatewayTokenAccount) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: 设备标识

    /// 首次启动生成并持久化的设备 ID，Passkey 注册与网关会话都复用它
    func deviceID() -> String {
        if let data = keychain.read(account: deviceIDAccount), let value = String(data: data, encoding: .utf8) {
            return value
        }
        let value = UUID().uuidString
        try? keychain.save(Data(value.utf8), account: deviceIDAccount)
        return value
    }

    // MARK: Tailscale authkey（内嵌模式）

    func saveTailnetAuthKey(_ key: String) throws {
        if key.isEmpty {
            try? keychain.delete(account: tailnetKeyAccount)
            return
        }
        try keychain.save(Data(key.utf8), account: tailnetKeyAccount, protection: .deviceUnlocked)
    }

    func loadTailnetAuthKey() -> String? {
        guard let data = keychain.read(account: tailnetKeyAccount) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    var hasTailnetAuthKey: Bool { loadTailnetAuthKey() != nil }
}