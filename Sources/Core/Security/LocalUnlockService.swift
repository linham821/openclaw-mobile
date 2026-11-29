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
    /// 供钥匙串读取复用（避免受生物识别保护的条目再弹一次系统验证）。
    /// 优先用纯生物识别策略：这样拿到的 context 才能解锁 `.biometryCurrentSet` 保护的条目。
    @discardableResult
    func authenticate(reason: String) async throws -> LAContext {
        var error: NSError?
        let biometric = LAContext()
        biometric.localizedCancelTitle = "取消"
        if biometric.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) {
            do {
                try await biometric.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason)
                return biometric
            } catch {
                // 用户取消或验证失败：直接返回，不自动降级成密码，避免连弹两次
                throw LocalUnlockError.failed(error.localizedDescription)
            }
        }

        let fallback = LAContext()
        fallback.localizedCancelTitle = "取消"
        guard fallback.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            throw LocalUnlockError.unavailable(error?.localizedDescription ?? "未设置设备密码")
        }
        do {
            try await fallback.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return fallback
        } catch {
            throw LocalUnlockError.failed(error.localizedDescription)
        }
    }
}