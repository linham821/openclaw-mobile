import Foundation
import LocalAuthentication

/// 设备本地解锁：Passkey 不可用（未配置域名/AASA）时的兜底方案。
/// 使用 Face ID / Touch ID / 设备密码验证「机主在场」，本身不产生网络凭据。
final class LocalUnlockService {
    enum LocalUnlockError: LocalizedError {
        case unavailable(String)
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .unavailable(let detail): return "设备解锁不可用：\(detail)"
            case .failed(let detail): return "解锁失败：\(detail)"
            }
        }
    }

    var biometryDescription: String {
        let context = LAContext()
        var error: NSError?
        _ = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
        switch context.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default: return "设备密码"
        }
    }

    func canAuthenticate() -> Bool {
        let context = LAContext()
        var error: NSError?
        return context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
    }

    /// 验证机主在场，并把验证过的 LAContext 交回去，
    /// 供钥匙串读取复用（避免受生物识别保护的条目再弹一次系统验证）
    @discardableResult
    func authenticate(reason: String) async throws -> LAContext {
        let context = LAContext()
        context.localizedCancelTitle = "取消"
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            throw LocalUnlockError.unavailable(error?.localizedDescription ?? "未设置设备密码")
        }
        do {
            try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return context
        } catch {
            throw LocalUnlockError.failed(error.localizedDescription)
        }
    }
}