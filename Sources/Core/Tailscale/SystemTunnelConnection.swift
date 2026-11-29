import Foundation

/// 系统隧道驱动：假定 iPhone 已安装 Tailscale 并登录同一 tailnet（或系统级 VPN 已连接）。
/// 此时 100.x 地址由系统路由投递，App 只需用普通 URLSession 访问。
final class SystemTunnelConnection: TailnetConnection {
    let kind: TailnetKind = .system
    private(set) lazy var urlSession: URLSession = SessionFactory.make()

    func activate() async throws {
        // 无需启动动作；实际可用性由 ReachabilityProbe 判定。
        // 这里只确保会话已创建（配置含禁止代理等约束）。
        _ = urlSession
    }

    func deactivate() {
        // 不主动断开系统隧道，避免影响用户其它 App
    }
}