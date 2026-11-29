import Foundation
import Network

/// 内嵌 Tailscale 驱动：在 App 进程内跑一个 tsnet 节点（libtailscale），
/// 应用内所有 URLSession 请求都从 tailnet 出口发出，不依赖系统 Tailscale App。
///
/// 流程：
/// 1. `tailscale_new` → 配置状态目录 / hostname → `tailscale_start`（非阻塞）
/// 2. 轮询 `tailscale_status_json`（走 tsnet 内存 LocalAPI，进程挂起后仍可用）：
///    - 拿到 AuthURL → 抛 `loginRequired`，由界面打开网页完成登录
///    - BackendState == "Running" → `tailscale_loopback` 拿到本机 SOCKS5 地址与凭据
/// 3. 把 SOCKS5 写进 `URLSessionConfiguration.proxyConfigurations`，
///    此后该 session 的每个请求（聊天、上传、探活）都经 tailnet 转发
///
/// 只在打开 `OPENCLAW_EMBEDDED_TAILSCALE` 编译标志并链接 libtailscale_ios.a 时生效，
/// 构建方式见 Scripts/build-libtailscale.sh。
final class EmbeddedTailnetConnection: TailnetConnection {
    let kind: TailnetKind = .embedded

    static var isLinked: Bool {
        #if OPENCLAW_EMBEDDED_TAILSCALE
        return true
        #else
        return false
        #endif
    }

    /// 需要用户打开网页完成 Tailscale 登录（主线程回调）
    var onLoginRequired: ((URL) -> Void)?
    /// 节点从「需登录/未就绪」变为 Running 后回调（主线程）
    var onReady: (() -> Void)?
    /// 节点状态摘要变化（主线程）
    var onDetailChange: ((String?) -> Void)?

    private let stateLock = NSLock()
    private var storedLoginURL: URL?
    private var storedDetail: String?
    private var storedSession: URLSession?
    private var fallbackSession: URLSession?

    private let stateDirectory: URL
    private let hostname: String

    #if OPENCLAW_EMBEDDED_TAILSCALE
    private var host: TailscaleNodeHost?
    private var monitorTask: Task<Void, Never>?
    #endif

    init(hostname: String = "openclaw-ios") {
        self.hostname = hostname
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("tailnet-state", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.stateDirectory = dir
    }

    // MARK: - TailnetConnection

    var loginURL: URL? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return storedLoginURL
    }

    var nodeDetail: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return storedDetail
    }

    var urlSession: URLSession {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let storedSession { return storedSession }
        if let fallbackSession { return fallbackSession }
        // 未激活时退化到普通 session：探测会失败，但不会崩，也不影响设置页展示
        let created = SessionFactory.make()
        fallbackSession = created
        return created
    }

    func activate() async throws {
        #if OPENCLAW_EMBEDDED_TAILSCALE
        if isSessionReady {
            // 有代理会话不代表节点还活着（进程被挂起/系统回收后会话会僵死），必须核对后端状态
            if await isNodeRunning { return }
            DiagnosticLog.shared.warning("内嵌 tailnet 会话存在但节点不在 Running，重建节点")
            await teardownNode()
        }

        let host = self.host ?? TailscaleNodeHost()
        self.host = host

        if let error = await host.start(stateDirectory: stateDirectory.path, hostname: hostname) {
            throw TailnetError.activationFailed(error)
        }
        setDetail("节点启动中…")

        // 最多等 10 秒：要么已成 Running，要么拿到登录链接交给界面
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let snapshot = await host.snapshot() {
                setDetail(Self.describe(snapshot))
                if snapshot.backendState == "Running" {
                    try await establishProxy(using: snapshot)
                    startMonitor(host)
                    return
                }
                if let url = snapshot.authURL {
                    setLoginURL(url)
                    notifyLogin(url)
                    // 用户可能在网页里登录完就回来，先挂上监视：Running 后自动建代理
                    startMonitor(host)
                    throw TailnetError.loginRequired(url)
                }
            }
            try await Task.sleep(nanoseconds: 400_000_000)
        }
        let tail = await host.logTail()
        throw TailnetError.activationFailed(
            tail.isEmpty ? "Tailscale 节点 10 秒内未就绪，请检查网络后重试" : "Tailscale 节点未就绪：\(tail)"
        )
        #else
        throw TailnetError.driverUnavailable("当前构建未链接 libtailscale，请改用「系统 Tailscale App」方式")
        #endif
    }

    func deactivate() {
        #if OPENCLAW_EMBEDDED_TAILSCALE
        monitorTask?.cancel()
        monitorTask = nil
        let closing = host
        host = nil
        if let closing {
            Task.detached { await closing.stop() }
        }
        #endif
        stateLock.lock()
        storedSession?.invalidateAndCancel()
        storedSession = nil
        storedLoginURL = nil
        stateLock.unlock()
        setDetail(nil)
    }

    /// 交互式登录完成后、或系统回收了 loopback 监听时重建节点。
    /// 节点身份已落在状态目录里，重建后通常秒级恢复 Running。
    func restart() async throws {
        #if OPENCLAW_EMBEDDED_TAILSCALE
        await teardownNode()
        try await activate()
        #else
        throw TailnetError.driverUnavailable("当前构建未链接 libtailscale")
        #endif
    }

    // MARK: - 内部

    /// 节点是否真的处于 Running（而不是只有一个僵死的代理会话）
    private var isNodeRunning: Bool {
        get async {
            #if OPENCLAW_EMBEDDED_TAILSCALE
            guard let host, let snapshot = await host.snapshot() else { return false }
            return snapshot.backendState == "Running"
            #else
            return false
            #endif
        }
    }

    /// 关闭节点、作废代理会话，恢复到「未激活」
    private func teardownNode() async {
        #if OPENCLAW_EMBEDDED_TAILSCALE
        monitorTask?.cancel()
        monitorTask = nil
        if let host {
            await host.stop()
        }
        host = nil
        #endif
        stateLock.lock()
        storedSession?.invalidateAndCancel()
        storedSession = nil
        storedLoginURL = nil
        stateLock.unlock()
        setDetail(nil)
    }

    private var isSessionReady: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return storedSession != nil
    }

    /// 节点掉线时作废代理会话，避免继续往僵死的 loopback 发请求
    private func invalidateSession() {
        stateLock.lock()
        storedSession?.invalidateAndCancel()
        storedSession = nil
        stateLock.unlock()
    }

    private func setDetail(_ value: String?) {
        stateLock.lock()
        storedDetail = value
        stateLock.unlock()
        Task { @MainActor [weak self] in
            self?.onDetailChange?(value)
        }
    }

    private func setLoginURL(_ value: URL?) {
        stateLock.lock()
        storedLoginURL = value
        stateLock.unlock()
    }

    private func notifyLogin(_ url: URL) {
        Task { @MainActor [weak self] in
            self?.onLoginRequired?(url)
        }
    }

    #if OPENCLAW_EMBEDDED_TAILSCALE

    private func establishProxy(using snapshot: TailnetSnapshot) async throws {
        guard let host else { throw TailnetError.activationFailed("Tailscale 节点句柄已释放") }
        guard let loopback = await host.loopback() else {
            throw TailnetError.activationFailed("tailscale_loopback 启动失败")
        }
        guard let port = NWEndpoint.Port(rawValue: loopback.port) else {
            throw TailnetError.activationFailed("loopback 代理端口无效")
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 600
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // 全流量走 tailnet：SOCKS5 的用户名固定 tsnet，密码是 loopback 下发的凭据
        let proxy = ProxyConfiguration(
            socksv5Proxy: .hostPort(host: NWEndpoint.Host(loopback.host), port: port)
        )
        proxy.applyCredential(username: "tsnet", password: loopback.credential)
        configuration.proxyConfigurations = [proxy]

        let session = URLSession(configuration: configuration)
        stateLock.lock()
        storedSession = session
        storedLoginURL = nil
        stateLock.unlock()

        DiagnosticLog.shared.info(
            "内嵌 tailnet 就绪：\(snapshot.ipv4 ?? "无 IPv4")，应用内流量经 SOCKS5 \(loopback.host):\(loopback.port)"
        )
    }

    /// 后台跟踪节点状态：登录完成 → 建代理并通知上层重探；掉线 → 更新摘要
    private func startMonitor(_ host: TailscaleNodeHost) {
        monitorTask?.cancel()
        monitorTask = Task { [weak self] in
            var announcedLogin: URL?
            var announcedReady = false
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, let snapshot = await host.snapshot() else { continue }
                self.setDetail(Self.describe(snapshot))

                if let url = snapshot.authURL {
                    if announcedLogin != url {
                        announcedLogin = url
                        self.setLoginURL(url)
                        self.notifyLogin(url)
                    }
                    continue
                }

                guard snapshot.backendState == "Running" else {
                    // 节点掉线：作废当前代理会话，等恢复后重建（否则会一直用僵死的 loopback）
                    if announcedReady {
                        announcedReady = false
                        self.invalidateSession()
                        DiagnosticLog.shared.warning("内嵌 tailnet 节点离开 Running（\(snapshot.backendState)），等待恢复")
                    }
                    continue
                }
                self.setLoginURL(nil)
                guard !announcedReady else { continue }
                if !self.isSessionReady {
                    do {
                        try await self.establishProxy(using: snapshot)
                    } catch {
                        DiagnosticLog.shared.warning("建立 tailnet 代理失败：\(error.localizedDescription)")
                        continue
                    }
                }
                announcedReady = true
                Task { @MainActor [weak self] in
                    self?.onReady?()
                }
            }
        }
    }

    private static func describe(_ snapshot: TailnetSnapshot) -> String {
        switch snapshot.backendState {
        case "Running":
            return snapshot.ipv4.map { "已登录 · \($0)" } ?? "已登录"
        case "NeedsLogin":
            return "需要登录 Tailscale 账号"
        case "NeedsMachineAuth":
            return "等待管理员批准本机"
        case "Starting":
            return "登录完成，正在建立连接…"
        case "Stopped":
            return "节点已停止"
        default:
            return "节点状态：\(snapshot.backendState)"
        }
    }

    #endif
}

#if OPENCLAW_EMBEDDED_TAILSCALE

// MARK: - C API 绑定（符号来自 libtailscale_ios.a）

@_silgen_name("tailscale_new")
private func ts_new() -> Int32
@_silgen_name("tailscale_start")
private func ts_start(_ sd: Int32) -> Int32
@_silgen_name("tailscale_close")
private func ts_close(_ sd: Int32) -> Int32
@_silgen_name("tailscale_set_dir")
private func ts_set_dir(_ sd: Int32, _ value: UnsafePointer<CChar>?) -> Int32
@_silgen_name("tailscale_set_hostname")
private func ts_set_hostname(_ sd: Int32, _ value: UnsafePointer<CChar>?) -> Int32
@_silgen_name("tailscale_set_logfd")
private func ts_set_logfd(_ sd: Int32, _ fd: Int32) -> Int32
@_silgen_name("tailscale_loopback")
private func ts_loopback(
    _ sd: Int32,
    _ addrOut: UnsafeMutablePointer<CChar>?,
    _ addrLen: Int,
    _ proxyOut: UnsafeMutablePointer<CChar>?,
    _ localOut: UnsafeMutablePointer<CChar>?
) -> Int32
@_silgen_name("tailscale_status_json")
private func ts_status_json(
    _ sd: Int32,
    _ jsonOut: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
) -> Int32
@_silgen_name("tailscale_errmsg")
private func ts_errmsg(_ sd: Int32, _ buffer: UnsafeMutablePointer<CChar>?, _ length: Int) -> Int32

struct TailnetSnapshot: Sendable {
    var backendState: String
    var authURL: URL?
    var ipv4: String?
    var ipv6: String?
}

struct TailnetLoopback: Sendable {
    var host: String
    var port: UInt16
    var credential: String
}

/// 串行化所有 libtailscale 调用（C 侧句柄非线程安全），并接管日志管道。
actor TailscaleNodeHost {
    private var handle: Int32 = -1
    private var logReader: FileHandle?
    private var logWriter: FileHandle?
    private var recentLog: [String] = []

    /// 返回 nil 表示启动成功，否则是错误文案
    func start(stateDirectory: String, hostname: String) -> String? {
        if handle >= 0 { return nil }
        let sd = ts_new()
        guard sd >= 0 else { return "tailscale_new 失败" }
        _ = ts_set_dir(sd, stateDirectory)
        _ = ts_set_hostname(sd, hostname)
        attachLog(to: sd)
        guard ts_start(sd) == 0 else {
            let message = Self.readError(sd)
            _ = ts_close(sd)
            closeLog()
            return message
        }
        handle = sd
        return nil
    }

    func snapshot() -> TailnetSnapshot? {
        guard handle >= 0 else { return nil }
        var out: UnsafeMutablePointer<CChar>?
        guard ts_status_json(handle, &out) == 0, let out else { return nil }
        defer { free(out) }
        let data = Data(bytes: out, count: strlen(out))
        guard let decoded = try? JSONDecoder().decode(RawStatus.self, from: data) else { return nil }
        let ips = decoded.tailscaleIPs ?? []
        let authURL = decoded.authURL.flatMap { $0.isEmpty ? nil : URL(string: $0) }
        return TailnetSnapshot(
            backendState: decoded.backendState ?? "NoState",
            authURL: authURL,
            ipv4: ips.first(where: { $0.contains(".") }),
            ipv6: ips.first(where: { $0.contains(":") })
        )
    }

    func loopback() -> TailnetLoopback? {
        guard handle >= 0 else { return nil }
        var address = [CChar](repeating: 0, count: 64)
        var proxyCredential = [CChar](repeating: 0, count: 33)
        var localAPICredential = [CChar](repeating: 0, count: 33)
        let result = ts_loopback(handle, &address, address.count, &proxyCredential, &localAPICredential)
        guard result == 0 else { return nil }
        let text = String(cString: address)
        let parts = text.split(separator: ":")
        guard parts.count == 2, let port = UInt16(parts[1]) else { return nil }
        return TailnetLoopback(
            host: String(parts[0]),
            port: port,
            credential: String(cString: proxyCredential)
        )
    }

    func stop() {
        if handle >= 0 {
            _ = ts_close(handle)
            handle = -1
        }
        closeLog()
    }

    /// 最近几行 tsnet 日志，仅用于把启动失败原因带回界面/诊断页
    func logTail(_ count: Int = 3) -> String {
        recentLog.suffix(count).joined(separator: " | ")
    }

    // MARK: - 日志管道

    private func attachLog(to sd: Int32) {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else {
            _ = ts_set_logfd(sd, -1)
            return
        }
        let readFD = fds[0]
        let writeFD = fds[1]
        guard ts_set_logfd(sd, writeFD) == 0 else {
            close(readFD)
            close(writeFD)
            return
        }
        let reader = FileHandle(fileDescriptor: readFD, closeOnDealloc: true)
        logWriter = FileHandle(fileDescriptor: writeFD, closeOnDealloc: true)
        logReader = reader
        reader.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            Task { await self?.ingest(data) }
        }
    }

    private func closeLog() {
        logReader?.readabilityHandler = nil
        try? logReader?.close()
        try? logWriter?.close()
        logReader = nil
        logWriter = nil
    }

    private func ingest(_ data: Data) {
        guard let text = String(data: data, encoding: .utf8) else { return }
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            recentLog.append(line)
        }
        if recentLog.count > 200 {
            recentLog.removeFirst(recentLog.count - 200)
        }
    }

    private struct RawStatus: Decodable {
        var backendState: String?
        var authURL: String?
        var tailscaleIPs: [String]?

        enum CodingKeys: String, CodingKey {
            case backendState = "BackendState"
            case authURL = "AuthURL"
            case tailscaleIPs = "TailscaleIPs"
        }
    }

    private static func readError(_ sd: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 512)
        _ = ts_errmsg(sd, &buffer, buffer.count)
        let message = String(cString: buffer)
        return message.isEmpty ? "tailscale 启动失败" : message
    }
}

#endif