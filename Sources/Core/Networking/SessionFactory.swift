import Foundation

/// 统一构造访问 Tailscale 内网网关的 URLSession。
/// - 关闭系统代理：内网地址经代理必然失败，且避免公司/运营商代理劫持
/// - 允许等待网络恢复后重连（配合 Tailscale 隧道建立过程）
enum SessionFactory {
    static func make(bypassProxy: Bool = true,
                     requestTimeout: TimeInterval = 120,
                     resourceTimeout: TimeInterval = 600) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.httpShouldSetCookies = false
        if bypassProxy {
            configuration.connectionProxyDictionary = [:]
        }
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }

    static func makeBackground(identifier: String) -> URLSession? {
        let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.waitsForConnectivity = true
        return URLSession(configuration: configuration)
    }
}