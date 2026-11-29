import Foundation
import Observation
import SwiftUI

/// 应用级组合根：把配置、连接、认证、聊天装配到一处，
/// 视图只依赖它，不直接接触 URLSession / Keychain。
@MainActor
@Observable
final class AppEnvironment {
    var settings: AppSettings
    var tailnetKind: TailnetKind
    var client: OpenClawClient
    var connection: ConnectionController
    var auth: AuthController
    var chat: ChatStore

    var showSettings = false
    var agentTargets: [String] = []
    var connectionTestMessage: String?
    /// 需要弹出 Tailscale 网页登录时由 RootView 呈现
    var tailnetLoginRequest: TailnetLoginRequest?

    private let settingsStore: SettingsStore
    private let sessionStore: SessionStore
    private var didBootstrap = false

    init(
        settingsStore: SettingsStore = SettingsStore(),
        sessionStore: SessionStore = SessionStore()
    ) {
        let loaded = settingsStore.load()
        let initialKind: TailnetKind = EmbeddedTailnetConnection.isLinked ? .embedded : .system
        self.settingsStore = settingsStore
        self.sessionStore = sessionStore
        self.settings = loaded
        self.tailnetKind = initialKind

        let connection = ConnectionController(settings: loaded, kind: initialKind)
        self.connection = connection
        let client = OpenClawClient(session: connection.urlSession)
        self.client = client
        self.auth = AuthController(
            sessionStore: sessionStore,
            client: client,
            requireBiometrics: loaded.requireAuthentication
        )
        self.chat = ChatStore(settings: loaded, client: client)
        self.chat.onAuthenticationExpired = { [weak self] in
            self?.auth.lock()
        }
        // 登录/解锁成功后把最新会话同步给聊天层（自动 Face ID 解锁也走这里）
        self.auth.onAuthenticated = { [weak self] in
            self?.syncChat()
        }
        // 内嵌节点需要网页登录：启动/连接过程中自动弹出登录页（同一时间只弹一次）
        self.connection.onLoginRequired = { [weak self] url in
            guard let self, self.tailnetLoginRequest == nil else { return }
            self.tailnetLoginRequest = TailnetLoginRequest(url: url)
        }
        // 代理地址变化意味着 URLSession 换了，client 必须跟着换
        self.connection.onSessionReplaced = { [weak self] in
            self?.rebuildClient()
        }
    }

    // MARK: - 生命周期

    func bootstrap() async {
        guard !didBootstrap else { return }
        didBootstrap = true

        #if DEBUG
        // 仅调试构建：支持用启动参数指向本地桩网关，便于在无 tailnet 的环境里端到端试运行
        if let demo = DemoLaunchConfig(arguments: ProcessInfo.processInfo.arguments) {
            await startDemo(demo)
            return
        }
        #endif

        auth.bootstrap(settings: settings)
        syncChat()

        // 已经登录过一次的设备：启动即自动唤起 Face ID / 指纹，不用手动点按钮
        await auth.autoUnlockIfNeeded(settings: settings)

        BackgroundRefreshCoordinator.shared.register { [weak self] in
            await self?.performBackgroundWork()
        }
        if settings.backgroundKeepAlive {
            BackgroundRefreshCoordinator.shared.schedule()
        }

        if tailnetKind == .embedded {
            // 内嵌节点与账号登录无关：App 一启动就把 tailnet 拉起来，
            // 未登录时会立刻弹出 Tailscale 网页登录，登录状态持久化在本机
            await connection.connect(auto: false)
        } else if auth.phase == .authenticated, settings.autoConnectOnLaunch {
            await connection.connect(auto: true)
        }
        DiagnosticLog.shared.info("应用启动完成，Tailnet 驱动：\(tailnetKind.title)")
    }

    func handleScenePhase(_ phase: ScenePhase) async {
        switch phase {
        case .active:
            await auth.refreshSessionIfNeeded(settings: settings)
            syncChat()
            if auth.phase == .locked {
                // 从后台回来也要重新认证一次（等同屏幕锁）
                await auth.autoUnlockIfNeeded(settings: settings)
            }
            if auth.phase == .authenticated {
                await connection.handleForeground()
            }
        case .background:
            auth.resetAutoUnlockAttempt()
            if settings.backgroundKeepAlive {
                BackgroundRefreshCoordinator.shared.schedule()
            }
        default:
            break
        }
    }

    /// 后台窗口：探活 + 会话续期
    func performBackgroundWork() async {
        await auth.refreshSessionIfNeeded(settings: settings)
        syncChat()
        await connection.refreshProbe()
        if settings.backgroundKeepAlive {
            BackgroundRefreshCoordinator.shared.schedule()
        }
    }

    // MARK: - 配置

    func apply(settings newSettings: AppSettings) {
        let kindChanged = tailnetKind == .embedded && !EmbeddedTailnetConnection.isLinked
        settings = newSettings
        settingsStore.save(newSettings)
        auth.updateAuthenticationRequirement(newSettings.requireAuthentication)

        connection.apply(settings: newSettings, kind: kindChanged ? .system : tailnetKind)
        if kindChanged { tailnetKind = .system }

        rebuildClient()
        connectionTestMessage = nil

        if auth.phase == .authenticated, newSettings.autoConnectOnLaunch {
            Task { await connection.connect(auto: true) }
        }
    }

    func switchTailnetKind(_ kind: TailnetKind) {
        guard kind.isAvailable else {
            connectionTestMessage = "当前构建未链接 libtailscale，无法使用内嵌模式"
            return
        }
        tailnetKind = kind
        connection.switchKind(to: kind)
        rebuildClient()
        if auth.phase == .authenticated {
            Task { await connection.connect(auto: true) }
        }
    }

    private func rebuildClient() {
        client = OpenClawClient(session: connection.urlSession)
        auth.updateClient(client)
        syncChat()
    }

    private func syncChat() {
        chat.configure(
            settings: settings,
            client: client,
            gatewayToken: auth.gatewayToken,
            bridgeSessionToken: auth.session?.sessionToken
        )
    }

    // MARK: - 连接与诊断

    func reconnect() {
        Task {
            syncChat()
            await connection.connect(auto: true)
        }
    }

    /// 打开 Tailscale 网页登录：已拿到登录链接就直接弹，否则重新连接让节点给出链接
    func presentTailnetLogin() {
        if let url = connection.loginURL {
            tailnetLoginRequest = TailnetLoginRequest(url: url)
        } else {
            reconnect()
        }
    }

    /// 用户在登录页点完成后：收起页面并重试连接
    func finishTailnetLogin() {
        tailnetLoginRequest = nil
        reconnect()
    }

    func testConnection() async {
        connectionTestMessage = "正在测试…"
        let result = await connection.refreshProbeForTest()
        guard result.reachable else {
            connectionTestMessage = "不可达：\(result.detail ?? "未知原因")"
            return
        }
        var message = "网关可达 \(result.latencyMilliseconds)ms"
        if let token = auth.gatewayToken {
            do {
                let targets = try await client.listAgentTargets(settings: settings, token: token)
                agentTargets = targets
                message += "，可用 agent：\(targets.count) 个"
            } catch {
                message += "，但模型列表读取失败：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)"
            }
        }
        connectionTestMessage = message
    }

    func loadAgentTargets() async {
        guard let token = auth.gatewayToken else { return }
        do {
            agentTargets = try await client.listAgentTargets(settings: settings, token: token)
        } catch {
            DiagnosticLog.shared.warning("读取 agent 列表失败")
        }
    }

    func signOut() {
        chat.stop()
        auth.signOut()
        syncChat()
    }

    #if DEBUG
    /// 调试模式：跳过登录，直接连本地桩网关并发一条消息，用于 CI 截图与端到端验证
    static func writeDemoMarker(_ line: String) {
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let url = dir.appendingPathComponent("demo-login.log")
        guard let data = "\(line)\n".data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }

    /// 调试模式：跳过登录，直接连本地桩网关并发一条消息，用于 CI 截图与端到端验证
    private func startDemo(_ demo: DemoLaunchConfig) async {
        settings.host = demo.host
        settings.port = demo.port
        settings.bridgeBaseURL = ""
        settings.requireAuthentication = false
        settings.autoConnectOnLaunch = true
        connection.apply(settings: settings)
        syncChat()

        // 指定了 -DemoLoginToken 时不走“跳过登录”，而是完整跑一遍真实登录链路：
        // /v1/models 校验令牌 → 写钥匙串会话 → 进入主界面
        if let loginToken = demo.loginToken {
            auth.bootstrap(settings: settings)
            await connection.connect(auto: false)
            await auth.signInWithToken(loginToken, settings: settings)
            let ok = auth.phase == .authenticated
            DiagnosticLog.shared.info("令牌登录链路：\(ok ? "成功" : "失败：\(auth.lastErrorMessage ?? "未知")")")
            // 写标记文件供 CI 断言（DiagnosticLog 只留在内存里，log show 抓不到）
            Self.writeDemoMarker(ok ? "ok" : "fail: \(auth.lastErrorMessage ?? "未知")")
            guard ok else { return }
            if let message = demo.message {
                try? await Task.sleep(nanoseconds: 800_000_000)
                chat.send(text: message)
            }
            return
        }

        auth.adoptDemoSession(token: demo.token)
        syncChat()
        await connection.connect(auto: false)
        DiagnosticLog.shared.info("调试模式：桩网关 \(demo.host):\(demo.port)")
        if let message = demo.message {
            try? await Task.sleep(nanoseconds: 800_000_000)
            chat.send(text: message)
        }
    }
    #endif
}

/// 包装 URL 以便 SwiftUI `.sheet(item:)` 使用（同一时间只弹一个登录页）
struct TailnetLoginRequest: Identifiable, Equatable {
    let id = UUID()
    let url: URL
}

#if DEBUG
/// 解析 `-DemoMode` 等启动参数（仅在 Debug 构建生效）
struct DemoLaunchConfig {
    var host = "127.0.0.1"
    var port = 18789
    var token = "demo-token"
    var message: String?
    /// 传入后走真实的令牌登录链路（用于在模拟器里验证登录，而不是直接跳过）
    var loginToken: String?

    init?(arguments: [String]) {
        guard arguments.contains("-DemoMode") else { return nil }
        func value(after key: String) -> String? {
            guard let index = arguments.firstIndex(of: key), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        host = value(after: "-DemoHost") ?? host
        port = Int(value(after: "-DemoPort") ?? "") ?? port
        token = value(after: "-DemoToken") ?? token
        message = value(after: "-DemoMessage")
        loginToken = value(after: "-DemoLoginToken")
    }
}
#endif