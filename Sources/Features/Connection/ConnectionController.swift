import Foundation
import Observation

/// 负责「连上 tailnet 并确认网关可达」。
/// 只做连接与探测，不掺业务逻辑，方便替换驱动与单元测试。
@MainActor
@Observable
final class ConnectionController {
    private(set) var status: TailnetStatus = .inactive
    private(set) var lastProbe: ProbeResult?
    private(set) var kind: TailnetKind
    /// 最近一次成功连接的时间，用于展示「连接时长/新鲜度」
    private(set) var connectedAt: Date?
    private(set) var isAutoRetrying = false
    /// 内嵌节点给出的网页登录地址
    private(set) var loginURL: URL?

    /// 需要打开 Tailscale 网页登录时回调（界面据此自动弹登录页）
    var onLoginRequired: ((URL) -> Void)?
    /// 底层 URLSession 被替换时回调（代理地址变化，上层 client 需要重建）
    var onSessionReplaced: (() -> Void)?

    private var connection: TailnetConnection
    private var probe: ReachabilityProbe
    private let monitor = NetworkMonitor()
    private var settings: AppSettings
    private var retryTask: Task<Void, Never>?
    private var monitorToken: UUID?
    private var isMonitoring = false

    init(settings: AppSettings, kind: TailnetKind) {
        let connection = TailnetConnectionFactory.make(kind: kind)
        self.settings = settings
        self.kind = kind
        self.connection = connection
        self.probe = ReachabilityProbe(session: connection.urlSession)
        bind(connection)
    }

    var urlSession: URLSession { connection.urlSession }

    /// 内嵌节点自报的状态摘要（已登录 IP / 需登录 / 等待批准…），由驱动回调镜像过来
    private(set) var nodeDetail: String?

    var displayDetail: String {
        switch status {
        case .active:
            if let probe = lastProbe {
                return "\(kind.title) · \(probe.latencyMilliseconds) ms"
            }
            return kind.title
        case .needsLogin:
            return "需要在网页中登录 Tailscale 账号"
        case .failed(let reason):
            return reason
        case .activating:
            return "正在建立隧道并探测网关…"
        case .inactive:
            return "点击连接以访问 \(settings.host)"
        }
    }

    func apply(settings newSettings: AppSettings, kind newKind: TailnetKind? = nil) {
        let hostChanged = newSettings.host != settings.host || newSettings.port != settings.port
        settings = newSettings
        if let newKind, newKind != kind {
            switchKind(to: newKind)
        } else if hostChanged, status.isActive {
            status = .inactive
            connectedAt = nil
        }
        if isMonitoring { startMonitoring() }
    }

    func switchKind(to newKind: TailnetKind) {
        guard newKind != kind else { return }
        connection.deactivate()
        connection = TailnetConnectionFactory.make(kind: newKind)
        bind(connection)
        // 驱动变了，探测必须换用新驱动持有的 URLSession（内嵌模式要挂 SOCKS5 代理）
        probe = ReachabilityProbe(session: connection.urlSession)
        kind = newKind
        status = .inactive
        connectedAt = nil
        lastProbe = nil
        loginURL = nil
        nodeDetail = nil
        onSessionReplaced?()
    }

    /// 连接并探测。auto 为 true 时会失败自动重试（指数退避）。
    func connect(auto: Bool = true) async {
        retryTask?.cancel()
        if connection.kind != kind {
            connection = TailnetConnectionFactory.make(kind: kind)
            bind(connection)
            probe = ReachabilityProbe(session: connection.urlSession)
        }
        status = .activating
        DiagnosticLog.shared.info("开始连接：\(kind.title) → \(settings.host):\(settings.port)")

        do {
            try await connection.activate()
        } catch TailnetError.loginRequired(let url) {
            presentLogin(url)
            return
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            status = .failed(message)
            DiagnosticLog.shared.error("隧道启动失败：\(message)")
            scheduleRetryIfNeeded(auto: auto)
            return
        }

        // 内嵌模式在激活时才生成带 SOCKS5 代理的会话，必须换用新会话再探测；
        // tailnet 刚起来时路由/DERP 可能还没收敛，多给几次退避重试，避免“刚连上就报失败”
        rebuildProbe()
        await probeWithRetry(maxAttempts: 5)

        if status.isActive {
            connectedAt = Date()
            loginURL = nil
            startMonitoring()
            DiagnosticLog.shared.info("网关可达，耗时 \(lastProbe?.latencyMilliseconds ?? 0)ms")
        } else {
            DiagnosticLog.shared.warning("网关不可达：\(lastProbe?.detail ?? "未知原因")")
            scheduleRetryIfNeeded(auto: auto)
        }
    }

    func disconnect() {
        retryTask?.cancel()
        retryTask = nil
        connection.deactivate()
        status = .inactive
        connectedAt = nil
        lastProbe = nil
        loginURL = nil
        DiagnosticLog.shared.info("已断开 tailnet 连接")
    }

    func refreshProbe() async {
        guard status.isActive else { return }
        lastProbe = await probe.probe(settings: settings)
        if lastProbe?.reachable == false {
            status = .failed(lastProbe?.detail ?? "连接中断")
            scheduleRetryIfNeeded(auto: true)
        }
    }

    /// 设置页「测试连接」使用：不受当前状态限制，直接探一次
    func refreshProbeForTest() async -> ProbeResult {
        let result = await probe.probe(settings: settings)
        lastProbe = result
        if result.reachable, !status.isActive {
            status = .active
            connectedAt = Date()
        }
        return result
    }

    /// 回到前台时调用：网络路径可能已变化，重新探测；必要时整体重建内嵌节点
    func handleForeground() async {
        if status.isActive {
            // 单次失败可能只是 DERP 切换/丢包，连续两次失败才认定为真的断了
            var result = await probe.probe(settings: settings)
            if !result.reachable {
                try? await Task.sleep(nanoseconds: 900_000_000)
                result = await probe.probe(settings: settings)
            }
            lastProbe = result
            if result.reachable { return }
            retryTask?.cancel()
            retryTask = nil
            status = .failed(result.detail ?? "连接中断")
            DiagnosticLog.shared.warning("前台恢复后网关仍不可达，重建 tailnet 传输")
            await restartTransport()
        } else if settings.autoConnectOnLaunch || status.needsLogin {
            await connect(auto: true)
        }
    }

    // MARK: - 内嵌登录 / 传输重建

    private func bind(_ connection: TailnetConnection) {
        guard let embedded = connection as? EmbeddedTailnetConnection else { return }
        embedded.onLoginRequired = { [weak self] url in
            Task { @MainActor in self?.presentLogin(url) }
        }
        embedded.onReady = { [weak self] in
            Task { @MainActor in await self?.handleTailnetReady() }
        }
        embedded.onDetailChange = { [weak self] detail in
            Task { @MainActor in self?.nodeDetail = detail }
        }
    }

    private func presentLogin(_ url: URL) {
        loginURL = url
        status = .needsLogin(url)
        DiagnosticLog.shared.info("Tailscale 需要网页登录，等待用户在浏览器完成授权")
        onLoginRequired?(url)
    }

    /// 网页登录完成 / 节点恢复 Running 后自动重探网关
    func handleTailnetReady() async {
        DiagnosticLog.shared.info("Tailscale 节点已就绪，重新探测网关")
        status = .activating
        rebuildProbe()
        await probeWithRetry(maxAttempts: 3)
        if status.isActive {
            connectedAt = Date()
            loginURL = nil
            startMonitoring()
        } else {
            scheduleRetryIfNeeded(auto: true)
        }
    }

    private func rebuildProbe() {
        probe = ReachabilityProbe(session: connection.urlSession)
        onSessionReplaced?()
    }

    /// iOS 挂起后 loopback 监听可能被系统回收：整体重启节点（身份已持久化，恢复很快）
    private func restartTransport() async {
        status = .activating
        do {
            try await connection.restart()
        } catch TailnetError.loginRequired(let url) {
            presentLogin(url)
            return
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            status = .failed(message)
            DiagnosticLog.shared.error("重建 tailnet 传输失败：\(message)")
            scheduleRetryIfNeeded(auto: true)
            return
        }
        rebuildProbe()
        await probeWithRetry(maxAttempts: 2)
        if status.isActive {
            connectedAt = Date()
            loginURL = nil
            startMonitoring()
        } else {
            scheduleRetryIfNeeded(auto: true)
        }
    }

    // MARK: - 内部

    private func probeWithRetry(maxAttempts: Int) async {
        for attempt in 1...maxAttempts {
            let result = await probe.probe(settings: settings)
            lastProbe = result
            if result.reachable {
                status = .active
                return
            }
            status = .failed(result.detail ?? "网关不可达")
            if attempt < maxAttempts {
                let delay = RetryPolicy.aggressive.delay(forAttempt: attempt)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    private func scheduleRetryIfNeeded(auto: Bool) {
        guard auto else { return }
        retryTask?.cancel()
        isAutoRetrying = true
        retryTask = Task { [weak self] in
            var attempt = 1
            while !Task.isCancelled {
                guard let self else { return }
                let delay = RetryPolicy.aggressive.delay(forAttempt: attempt)
                DiagnosticLog.shared.info("将在 \(String(format: "%.1f", delay))s 后重试连接（第 \(attempt) 次）")
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                if Task.isCancelled { return }
                if self.status.isActive { return }
                await self.connect(auto: false)
                if self.status.isActive {
                    self.isAutoRetrying = false
                    return
                }
                attempt = min(attempt + 1, 6)
            }
            self?.isAutoRetrying = false
        }
    }

    private func startMonitoring() {
        if !isMonitoring {
            isMonitoring = true
            monitor.start()
        }
        if let token = monitorToken { monitor.remove(token) }
        monitorToken = monitor.observe { [weak self] path in
            guard let self else { return }
            if case .unsatisfied = path {
                Task { @MainActor in
                    if self.status.isActive {
                        self.status = .failed("系统网络已断开")
                        DiagnosticLog.shared.warning("网络路径不可用，等待恢复")
                    }
                }
            } else {
                Task { @MainActor in
                    if !self.status.isActive {
                        await self.connect(auto: true)
                    } else {
                        await self.refreshProbe()
                    }
                }
            }
        }
    }
}