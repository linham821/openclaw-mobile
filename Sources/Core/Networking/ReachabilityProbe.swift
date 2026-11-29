import Foundation

struct ProbeResult: Equatable {
    var reachable: Bool
    var latencyMilliseconds: Int
    var detail: String?
}

/// 轻量连通性探针：打网关 `/health`，同时给出往返时延用于状态展示
struct ReachabilityProbe {
    let session: URLSession

    init(session: URLSession = SessionFactory.make(requestTimeout: 5, resourceTimeout: 10)) {
        self.session = session
    }

    func probe(settings: AppSettings) async -> ProbeResult {
        guard let url = settings.healthURL else {
            return ProbeResult(reachable: false, latencyMilliseconds: 0, detail: "网关地址无效")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 4
        let started = Date()
        do {
            let (data, response) = try await session.data(for: request)
            let elapsed = Int(Date().timeIntervalSince(started) * 1000)
            guard let http = response as? HTTPURLResponse else {
                return ProbeResult(reachable: false, latencyMilliseconds: elapsed, detail: "无 HTTP 响应")
            }
            guard (200..<300).contains(http.statusCode) else {
                return ProbeResult(reachable: false, latencyMilliseconds: elapsed, detail: "网关返回 \(http.statusCode)")
            }
            let health = try? JSONDecoder().decode(GatewayHealth.self, from: data)
            if health?.ok == true {
                return ProbeResult(reachable: true, latencyMilliseconds: elapsed, detail: nil)
            }
            return ProbeResult(reachable: false, latencyMilliseconds: elapsed, detail: "网关未就绪")
        } catch {
            let elapsed = Int(Date().timeIntervalSince(started) * 1000)
            return ProbeResult(reachable: false, latencyMilliseconds: elapsed, detail: Self.describe(error))
        }
    }

    static func describe(_ error: Error) -> String {
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return error.localizedDescription }
        switch nsError.code {
        case NSURLErrorTimedOut:
            return "连接超时，请确认 Tailscale 已连接且 Mac 在线"
        case NSURLErrorCannotConnectToHost:
            return "端口不可达，请确认网关监听 0.0.0.0 且防火墙放行"
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
            return "无法解析主机地址"
        case NSURLErrorNotConnectedToInternet:
            return "设备当前无网络"
        case NSURLErrorNetworkConnectionLost:
            return "连接被中断"
        default:
            return nsError.localizedDescription
        }
    }
}