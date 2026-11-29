import Foundation

/// 面向用户的错误模型：区分「网络不可达」「鉴权失败」「网关拒绝」三类排障方向。
enum AppError: LocalizedError, Equatable {
    case invalidConfiguration(String)
    case notAuthenticated
    case tailnetUnavailable(String)
    case transport(String)
    case unauthorized(String)
    case rateLimited(retryAfter: TimeInterval?)
    case server(code: Int, message: String)
    case decoding(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let detail):
            return "配置有误：\(detail)"
        case .notAuthenticated:
            return "尚未完成身份验证"
        case .tailnetUnavailable(let detail):
            return "Tailscale 内网不可达：\(detail)"
        case .transport(let detail):
            return "网络请求失败：\(detail)"
        case .unauthorized(let detail):
            return "网关鉴权失败：\(detail)"
        case .rateLimited(let retryAfter):
            if let retryAfter {
                return "请求过于频繁，请在 \(Int(retryAfter)) 秒后重试"
            }
            return "请求过于频繁，请稍后重试"
        case .server(let code, let message):
            return "网关返回错误（\(code)）：\(message)"
        case .decoding(let detail):
            return "响应解析失败：\(detail)"
        case .cancelled:
            return "已取消"
        }
    }

    /// 是否值得自动重试
    var isRetryable: Bool {
        switch self {
        case .transport, .rateLimited:
            return true
        case .server(let code, _):
            return code >= 500
        default:
            return false
        }
    }
}

/// OpenAI 兼容错误体
struct OpenAIErrorEnvelope: Decodable {
    struct Payload: Decodable {
        let message: String?
        let type: String?
        let code: String?
    }
    let error: Payload
}