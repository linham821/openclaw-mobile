import Foundation
import Observation

/// 认证编排：Passkey 优先，设备生物识别兜底，手动令牌作为应急通道。
/// 三条路径最终都落到 `AuthSession`（含网关令牌），并存进 Keychain。
@MainActor
@Observable
final class AuthController {
    enum Phase: Equatable {
        case launching
        case locked
        case working(String)
        case authenticated
    }

    private(set) var phase: Phase = .launching
    private(set) var session: AuthSession?
    private(set) var lastErrorMessage: String?

    private let sessionStore: SessionStore
    private let localUnlock: LocalUnlockService
    private let passkey: PasskeyService
    private let bridge: BridgeClient
    private var client: OpenClawClient
    private var requireBiometrics: Bool
    private var didAttemptAutoUnlock = false

    /// 登录成功后通知上层（刷新 client、重建聊天上下文）
    var onAuthenticated: (() -> Void)?

    init(
        sessionStore: SessionStore,
        localUnlock: LocalUnlockService = LocalUnlockService(),
        passkey: PasskeyService? = nil,
        bridge: BridgeClient = BridgeClient(),
        client: OpenClawClient = OpenClawClient(),
        requireBiometrics: Bool
    ) {
        self.sessionStore = sessionStore
        self.localUnlock = localUnlock
        self.passkey = passkey ?? PasskeyService()
        self.bridge = bridge
        self.client = client
        self.requireBiometrics = requireBiometrics
    }

    var gatewayToken: String? { session?.gatewayToken }
    var hasStoredSession: Bool { session != nil }
    var deviceID: String { sessionStore.deviceID() }

    /// 启动时决定落地页面：开启鉴权就必须先解锁，即使是已保存的会话
    func bootstrap(settings: AppSettings) {
        requireBiometrics = settings.requireAuthentication
        let configured = hasConfiguredSignIn
        if settings.requireAuthentication {
            // 不在这里读钥匙串：受生物识别保护的条目会在后台线程外弹验证，
            // 统一交给 autoUnlockIfNeeded 在界面就绪后触发
            phase = .locked
        } else if configured, let stored = sessionStore.loadSession() {
            session = stored
            phase = .authenticated
        } else {
            phase = .locked
        }
        DiagnosticLog.shared.info("认证初始化：\(configured ? "已登录过" : "尚未登录")，鉴权\(settings.requireAuthentication ? "开启" : "关闭")")
    }

    // MARK: - 设备解锁（Passkey 的兜底）

    /// 本机是否已经登录过。
    /// 只看本地标记，绝不查钥匙串：受 Face ID 保护的条目在读取时会弹系统验证，
    /// 而这个属性在 SwiftUI body 里被反复求值，查钥匙串会造成“无限弹 Face ID”。
    var hasConfiguredSignIn: Bool { UserDefaults.standard.bool(forKey: Self.didSignInKey) }

    private static let didSignInKey = "openclaw.didSignInOnce"
    private var lastAutoUnlockAt: Date?

    /// 启动/回前台时自动唤起一次生物识别，效果等同于屏幕锁：不用手动点按钮
    func autoUnlockIfNeeded(settings: AppSettings) async {
        guard phase == .locked, !didAttemptAutoUnlock, hasConfiguredSignIn else { return }
        // 兜底节流：任何异常路径都不许短时间内连续弹验证
        if let last = lastAutoUnlockAt, Date().timeIntervalSince(last) < 15 { return }
        didAttemptAutoUnlock = true
        lastAutoUnlockAt = Date()
        await unlockWithDevice(settings: settings)
    }

    func unlockWithDevice(settings: AppSettings) async {
        lastErrorMessage = nil
        phase = .working("正在验证 \(localUnlock.biometryDescription)…")
        do {
            let context = try await localUnlock.authenticate(reason: "解锁 OpenClaw 并读取网关访问令牌")
            if let stored = sessionStore.loadSession(context: context) {
                session = stored
                phase = .authenticated
                UserDefaults.standard.set(true, forKey: Self.didSignInKey)
                DiagnosticLog.shared.info("设备解锁成功，恢复已有会话")
                onAuthenticated?()
            } else {
                // 会话条目丢了/被系统清空：清掉标记，让用户走一次正常登录
                UserDefaults.standard.removeObject(forKey: Self.didSignInKey)
                phase = .locked
                lastErrorMessage = "登录状态已失效，请重新使用 Passkey 或网关令牌登录"
            }
        } catch {
            phase = .locked
            lastErrorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            DiagnosticLog.shared.warning("设备解锁失败：\(lastErrorMessage ?? "")")
        }
    }

    // MARK: - Passkey

    func signInWithPasskey(settings: AppSettings) async {
        lastErrorMessage = nil
        guard !settings.passkeyRelyingPartyID.isEmpty, let baseURL = settings.bridgeURL else {
            lastErrorMessage = "请先在设置中填写 Passkey 域名（RP ID）与 Bridge 地址"
            return
        }
        phase = .working("正在唤起 Passkey…")
        do {
            let challenge: PasskeyChallenge
            let credential: WebAuthnCredential
            let result: BridgeSession

            if hasConfiguredSignIn {
                // 已有设备记录，走断言登录（不能查钥匙串，否则会弹 Face ID）
                challenge = try await bridge.loginOptions(baseURL: baseURL, deviceID: deviceID)
                credential = try await passkey.assert(challenge: challenge)
                result = try await bridge.verifyLogin(
                    baseURL: baseURL,
                    challengeID: challenge.challengeId,
                    credential: credential
                )
            } else {
                challenge = try await bridge.registrationOptions(baseURL: baseURL, deviceName: settings.deviceDisplayName)
                credential = try await passkey.register(challenge: challenge, deviceName: settings.deviceDisplayName)
                result = try await bridge.verifyRegistration(
                    baseURL: baseURL,
                    challengeID: challenge.challengeId,
                    deviceName: settings.deviceDisplayName,
                    credential: credential
                )
            }

            let gatewayToken: String
            if let token = result.gatewayToken, !token.isEmpty {
                gatewayToken = token
            } else {
                let response = try await bridge.gatewayToken(baseURL: baseURL, sessionToken: result.sessionToken)
                gatewayToken = response.token
            }

            let newSession = AuthSession(
                method: .passkey,
                deviceID: result.deviceId,
                sessionToken: result.sessionToken,
                refreshToken: result.refreshToken,
                gatewayToken: gatewayToken,
                expiresAt: result.expiresIn.map { Date().addingTimeInterval(TimeInterval($0)) },
                updatedAt: Date()
            )
            try sessionStore.saveSession(newSession, requireBiometrics: requireBiometrics)
            session = newSession
            phase = .authenticated
            UserDefaults.standard.set(true, forKey: Self.didSignInKey)
            DiagnosticLog.shared.info("Passkey 登录成功，设备 \(result.deviceId.prefix(8))")
            onAuthenticated?()
        } catch {
            phase = .locked
            lastErrorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            DiagnosticLog.shared.error("Passkey 登录失败：\(lastErrorMessage ?? "")")
        }
    }

    // MARK: - 手动令牌

    func signInWithToken(_ token: String, settings: AppSettings) async {
        lastErrorMessage = nil
        let trimmed = OpenClawClient.normalizedToken(token)
        guard !trimmed.isEmpty else {
            lastErrorMessage = "令牌不能为空"
            return
        }
        phase = .working("正在验证令牌…")
        do {
            _ = try await client.listAgentTargets(settings: settings, token: trimmed)
            let newSession = AuthSession(
                method: .manualToken,
                deviceID: deviceID,
                sessionToken: nil,
                refreshToken: nil,
                gatewayToken: trimmed,
                expiresAt: nil,
                updatedAt: Date()
            )
            try sessionStore.saveSession(newSession, requireBiometrics: requireBiometrics)
            session = newSession
            phase = .authenticated
            UserDefaults.standard.set(true, forKey: Self.didSignInKey)
            DiagnosticLog.shared.info("手动令牌验证通过（长度 \(trimmed.count)）")
            onAuthenticated?()
        } catch {
            phase = .locked
            lastErrorMessage = Self.loginFailureMessage(for: error, settings: settings, tokenLength: trimmed.count)
            DiagnosticLog.shared.error("令牌验证失败：\(error.localizedDescription)")
        }
    }

    private static func loginFailureMessage(for error: Error, settings: AppSettings, tokenLength: Int) -> String {
        if let appError = error as? AppError, case .unauthorized = appError {
            return "网关拒绝了该令牌（401）。请确认复制的是 \(settings.host):\(settings.port) 这台机器 openclaw.json 里 gateway.auth.token 的完整值（当前输入 \(tokenLength) 位）。"
        }
        return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    // MARK: - 会话维护

    /// 令牌即将过期时用 refreshToken 续期；失败则要求重新登录
    func refreshSessionIfNeeded(settings: AppSettings) async {
        guard let current = session, current.method == .passkey, current.needsRefresh,
              let refreshToken = current.refreshToken, let baseURL = settings.bridgeURL else { return }
        do {
            let refreshed = try await bridge.refresh(baseURL: baseURL, refreshToken: refreshToken)
            let gatewayToken = try await bridge
                .gatewayToken(baseURL: baseURL, sessionToken: refreshed.sessionToken)
                .token
            let updated = AuthSession(
                method: .passkey,
                deviceID: refreshed.deviceId,
                sessionToken: refreshed.sessionToken,
                refreshToken: refreshed.refreshToken ?? refreshToken,
                gatewayToken: gatewayToken,
                expiresAt: refreshed.expiresIn.map { Date().addingTimeInterval(TimeInterval($0)) },
                updatedAt: Date()
            )
            try sessionStore.saveSession(updated, requireBiometrics: requireBiometrics)
            session = updated
            DiagnosticLog.shared.info("会话续期成功")
        } catch {
            DiagnosticLog.shared.warning("会话续期失败，需重新登录")
            phase = .locked
            lastErrorMessage = "会话已过期，请重新登录"
        }
    }

    func lock() {
        session = nil
        phase = .locked
    }

    /// 退到后台时重置一次性标记：下次回到前台再自动认证一次（像屏幕锁一样）
    func resetAutoUnlockAttempt() {
        didAttemptAutoUnlock = false
    }

    /// 设置里切换了「启动鉴权」后同步存储策略
    func updateAuthenticationRequirement(_ required: Bool) {
        requireBiometrics = required
        if let current = session {
            try? sessionStore.saveSession(current, requireBiometrics: required)
        }
    }

    /// 连接驱动切换后，令牌校验需使用新的 URLSession
    func updateClient(_ newClient: OpenClawClient) {
        client = newClient
    }

    #if DEBUG
    /// 调试构建专用：直接采用一个内存会话，不写入钥匙串（CI 截图 / 本地桩网关试运行）
    func adoptDemoSession(token: String) {
        session = AuthSession(
            method: .manualToken,
            deviceID: "demo-device",
            sessionToken: nil,
            refreshToken: nil,
            gatewayToken: token,
            expiresAt: nil,
            updatedAt: Date()
        )
        phase = .authenticated
    }
    #endif

    func signOut() {
        session = nil
        sessionStore.clearSession()
        UserDefaults.standard.removeObject(forKey: Self.didSignInKey)
        didAttemptAutoUnlock = false
        phase = .locked
        DiagnosticLog.shared.info("已退出登录并清除本地会话")
    }
}