import Foundation

/// 配置持久化。非敏感项写 UserDefaults，敏感项（网关令牌、tailnet authkey）走 Keychain。
struct SettingsStore {
    private let defaults: UserDefaults
    private let key = "app.settings.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> AppSettings {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        return decoded
    }

    func save(_ settings: AppSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: key)
    }

    func reset() {
        defaults.removeObject(forKey: key)
    }

    /// 诊断信息导出：隐去令牌，只暴露连接相关字段，便于排障时贴给他人
    static func diagnosticSummary(settings: AppSettings, tailnet: TailnetStatus, probe: ProbeResult?) -> String {
        var lines: [String] = []
        lines.append("App 版本: 1.0.0 (1)")
        lines.append("网关: \(settings.gatewayScheme)://\(settings.host):\(settings.port)")
        lines.append("Agent 目标: \(settings.modelTarget)")
        lines.append("Bridge: \(settings.bridgeBaseURL.isEmpty ? "未配置" : settings.bridgeBaseURL)")
        lines.append("Passkey RP: \(settings.passkeyRelyingPartyID.isEmpty ? "未配置" : settings.passkeyRelyingPartyID)")
        lines.append("Tailnet 状态: \(tailnet.label)")
        if let probe {
            lines.append("探测结果: \(probe.reachable ? "可达" : "不可达") \(probe.latencyMilliseconds)ms \(probe.detail ?? "")")
        }
        lines.append("鉴权: \(settings.requireAuthentication ? "已开启" : "已关闭")")
        return lines.joined(separator: "\n")
    }
}