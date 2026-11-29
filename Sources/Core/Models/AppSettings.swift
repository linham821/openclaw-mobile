import Foundation

/// 应用级配置。全部字段都是可序列化的，便于持久化与「导出诊断信息」。
struct AppSettings: Codable, Equatable {
    // MARK: 网关连接
    /// OpenClaw 网关所在主机（默认走 Tailscale 内网地址的 Mac）
    var host: String = "100.69.121.57"
    var port: Int = 18789
    var useTLS: Bool = false
    /// Tailscale 内网必须直连，禁止系统代理
    var bypassSystemProxy: Bool = true

    // MARK: 会话与模型
    /// 多 agent 的 Gateway 必须显式指定 agent，否则 /v1/chat/completions 会返回 invalid_request_error
    var agentID: String = "coordinator"
    var streamingEnabled: Bool = true
    var maxTokens: Int = 2048
    var temperature: Double = 0.7
    var systemPrompt: String = ""

    // MARK: 网络行为
    var autoConnectOnLaunch: Bool = true
    /// 后台保活：系统允许的最低频率下做一次连通性体检
    var backgroundKeepAlive: Bool = true

    // MARK: 认证
    /// 开启后启动即要求 Passkey / 设备生物识别解锁
    var requireAuthentication: Bool = true
    /// Passkey 的 Relying Party ID，必须是可通过 HTTPS 访问并托管 AASA 的域名
    /// 例：macbook-pro.tailnet-xxxx.ts.net（Tailscale Serve 签发的受信证书域名）
    var passkeyRelyingPartyID: String = ""
    /// 伴生 Bridge 服务地址，负责 WebAuthn 校验、网关令牌下发与文件中转
    var bridgeBaseURL: String = "http://100.69.121.57:18790"
    var deviceDisplayName: String = "iPhone"

    // MARK: 派生 URL
    var gatewayScheme: String { useTLS ? "https" : "http" }

    var gatewayBaseURL: URL? {
        URL(string: "\(gatewayScheme)://\(host):\(port)")
    }

    var chatCompletionsURL: URL? {
        gatewayBaseURL?.appendingPathComponent("v1/chat/completions")
    }

    var modelsURL: URL? {
        gatewayBaseURL?.appendingPathComponent("v1/models")
    }

    var healthURL: URL? {
        gatewayBaseURL?.appendingPathComponent("health")
    }

    var bridgeURL: URL? {
        URL(string: bridgeBaseURL)
    }

    /// 网关侧「agent 目标」写法，参见 OpenAI HTTP API 文档
    var modelTarget: String {
        if agentID.isEmpty || agentID == "default" { return "openclaw/default" }
        return "openclaw/\(agentID)"
    }

    /// 传给网关的会话键，保证同一会话的多轮对话命中同一个 agent session
    func conversationUser(for conversationID: UUID) -> String {
        "conv:\(conversationID.uuidString.lowercased())"
    }

    /// 基础校验：只拦截会让连接必然失败的错误配置
    func validate() -> [String] {
        var issues: [String] = []
        if host.trimmingCharacters(in: .whitespaces).isEmpty { issues.append("网关地址不能为空") }
        if !(1...65535).contains(port) { issues.append("端口需在 1-65535 之间") }
        if maxTokens < 1 { issues.append("最大输出 Token 必须大于 0") }
        if !(0...2).contains(temperature) { issues.append("温度需在 0-2 之间") }
        if !bridgeBaseURL.isEmpty, URL(string: bridgeBaseURL) == nil { issues.append("Bridge 地址格式不正确") }
        return issues
    }
}