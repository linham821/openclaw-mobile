import Foundation

/// Tailscale 连接方式。两种驱动共用同一套上层逻辑：
/// - `.embedded`：集成 libtailscale（tsnet），App 自己就是 tailnet 节点，真正「VPN 内置」
/// - `.system`：复用 iPhone 上 Tailscale App 建立的 NetworkExtension 隧道
enum TailnetKind: String, Codable, CaseIterable, Identifiable {
    case embedded
    case system

    var id: String { rawValue }

    var title: String {
        switch self {
        case .embedded: return "内嵌 Tailscale"
        case .system: return "系统 Tailscale App"
        }
    }

    var subtitle: String {
        switch self {
        case .embedded: return "应用内直连 tailnet，无需安装其它 App"
        case .system: return "使用已安装的 Tailscale 建立隧道，最稳定"
        }
    }

    /// 当前构建是否支持该驱动
    var isAvailable: Bool {
        switch self {
        case .embedded: return EmbeddedTailnetConnection.isLinked
        case .system: return true
        }
    }
}

enum TailnetStatus: Equatable {
    case inactive
    case activating
    case active
    /// 内嵌节点需要用户在网页完成 Tailscale 登录
    case needsLogin(URL)
    case failed(String)

    var isActive: Bool { self == .active }

    var needsLogin: Bool {
        if case .needsLogin = self { return true }
        return false
    }

    var label: String {
        switch self {
        case .inactive: return "未连接"
        case .activating: return "连接中"
        case .active: return "已连接"
        case .needsLogin: return "需登录"
        case .failed: return "连接失败"
        }
    }
}

protocol TailnetConnection: AnyObject {
    var kind: TailnetKind { get }
    /// 需要网页登录时的地址（内嵌模式才有）
    var loginURL: URL? { get }
    /// 节点状态摘要，用于设置页展示
    var nodeDetail: String? { get }
    func activate() async throws
    func deactivate()
    /// 重建底层传输：iOS 挂起后 loopback 监听可能被系统回收，需要整体重启节点
    func restart() async throws
    /// 返回用于访问 tailnet 的 URLSession（内嵌驱动会挂 SOCKS5 代理）
    var urlSession: URLSession { get }
}

extension TailnetConnection {
    var loginURL: URL? { nil }
    var nodeDetail: String? { nil }

    func restart() async throws {
        deactivate()
        try await activate()
    }
}

enum TailnetError: LocalizedError {
    case driverUnavailable(String)
    case activationFailed(String)
    case loginRequired(URL)

    var errorDescription: String? {
        switch self {
        case .driverUnavailable(let detail):
            return "该连接方式不可用：\(detail)"
        case .activationFailed(let detail):
            return "隧道启动失败：\(detail)"
        case .loginRequired:
            return "需要在网页中登录 Tailscale 账号"
        }
    }
}

enum TailnetConnectionFactory {
    static func make(kind: TailnetKind) -> TailnetConnection {
        switch kind {
        case .embedded:
            return EmbeddedTailnetConnection()
        case .system:
            return SystemTunnelConnection()
        }
    }

    /// 优先内嵌；未链接 libtailscale 时自动回退到系统隧道
    static func makePreferred() -> TailnetConnection {
        if EmbeddedTailnetConnection.isLinked {
            return EmbeddedTailnetConnection()
        }
        return SystemTunnelConnection()
    }
}