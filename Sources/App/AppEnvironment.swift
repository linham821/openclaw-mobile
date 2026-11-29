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
    }

    // MARK: - 生命周期

    func bootstrap() async {
        guard !didBootstrap else { return }
        didBootstrap = true

        auth.bootstrap(settings: settings)
        syncChat()

        BackgroundRefreshCoordinator.shared.register { [weak self] in
            await self?.performBackgroundWork()
        }
        if settings.backgroundKeepAlive {
            BackgroundRefreshCoordinator.shared.schedule()
        }

        if auth.phase == .authenticated, settings.autoConnectOnLaunch {
            await connection.connect(auto: true)
        }
        DiagnosticLog.shared.info("应用启动完成，Tailnet 驱动：\(tailnetKind.title)")
    }

    func handleScenePhase(_ phase: ScenePhase) async {
        switch phase {
        case .active:
            await auth.refreshSessionIfNeeded(settings: settings)
            syncChat()
            if auth.phase == .authenticated {
                await connection.handleForeground()
            }
        case .background:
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
}