import AuthenticationServices
import Foundation
import UIKit

/// WebAuthn 原生实现：把 Bridge 下发的挑战翻译成 ASAuthorization 请求，
/// 再把系统返回的 attestation / assertion 编码成服务端可验证的 JSON。
/// 私钥始终留在 Secure Enclave，App 与服务器都拿不到。
@MainActor
final class PasskeyService: NSObject {
    enum PasskeyError: LocalizedError {
        case badChallenge(String)
        case unexpectedCredential
        case cancelled
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .badChallenge(let detail): return "挑战数据无效：\(detail)"
            case .unexpectedCredential: return "系统返回了非预期的凭证类型"
            case .cancelled: return "已取消 Passkey 操作"
            case .failed(let detail): return "Passkey 操作失败：\(detail)"
            }
        }
    }

    private var continuation: CheckedContinuation<ASAuthorization, Error>?
    private var activeController: ASAuthorizationController?

    /// 注册新 Passkey（设备首次登录）
    func register(challenge: PasskeyChallenge, deviceName: String) async throws -> WebAuthnCredential {
        guard let challengeData = Base64URL.decode(challenge.challenge) else {
            throw PasskeyError.badChallenge("challenge")
        }
        guard let userIDString = challenge.userId,
              let userID = Base64URL.decode(userIDString) else {
            throw PasskeyError.badChallenge("userId")
        }

        let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: challenge.rpId)
        let request = provider.createCredentialRegistrationRequest(
            challenge: challengeData,
            name: challenge.userName ?? deviceName,
            userID: userID
        )
        if let excluded = challenge.excludeCredentials {
            request.excludeCredentials = excluded.compactMap { descriptor in
                guard let data = Base64URL.decode(descriptor.id) else { return nil }
                return ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: data)
            }
        }

        let authorization = try await perform(request)
        guard let registration = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialRegistration else {
            throw PasskeyError.unexpectedCredential
        }

        let credentialID = Base64URL.encode(registration.credentialID)
        return WebAuthnCredential(
            id: credentialID,
            rawId: credentialID,
            type: "public-key",
            response: .init(
                clientDataJSON: Base64URL.encode(registration.rawClientDataJSON),
                attestationObject: registration.rawAttestationObject.map(Base64URL.encode),
                authenticatorData: nil,
                signature: nil,
                userHandle: nil
            ),
            authenticatorAttachment: "platform",
            clientExtensionResults: [:]
        )
    }

    /// 已有 Passkey 的断言登录
    func assert(challenge: PasskeyChallenge) async throws -> WebAuthnCredential {
        guard let challengeData = Base64URL.decode(challenge.challenge) else {
            throw PasskeyError.badChallenge("challenge")
        }

        let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: challenge.rpId)
        let request = provider.createCredentialAssertionRequest(challenge: challengeData)
        if let allowed = challenge.allowCredentials, !allowed.isEmpty {
            request.allowedCredentials = allowed.compactMap { descriptor in
                guard let data = Base64URL.decode(descriptor.id) else { return nil }
                return ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: data)
            }
        }

        let authorization = try await perform(request)
        guard let assertion = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion else {
            throw PasskeyError.unexpectedCredential
        }

        let credentialID = Base64URL.encode(assertion.credentialID)
        return WebAuthnCredential(
            id: credentialID,
            rawId: credentialID,
            type: "public-key",
            response: .init(
                clientDataJSON: Base64URL.encode(assertion.rawClientDataJSON),
                attestationObject: nil,
                authenticatorData: Base64URL.encode(assertion.rawAuthenticatorData),
                signature: Base64URL.encode(assertion.signature),
                userHandle: assertion.userID.map(Base64URL.encode)
            ),
            authenticatorAttachment: "platform",
            clientExtensionResults: [:]
        )
    }

    private func perform(_ request: ASAuthorizationRequest) async throws -> ASAuthorization {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let controller = ASAuthorizationController(authorizationRequests: [request])
            controller.delegate = self
            controller.presentationContextProvider = self
            activeController = controller
            controller.performRequests()
        }
    }

    private func finish(_ result: Result<ASAuthorization, Error>) {
        activeController = nil
        let pending = continuation
        continuation = nil
        pending?.resume(with: result)
    }
}

extension PasskeyService: ASAuthorizationControllerDelegate {
    func authorizationController(
        controller: ASAuthorizationController,
        didCompleteWithAuthorization authorization: ASAuthorization
    ) {
        finish(.success(authorization))
    }

    func authorizationController(
        controller: ASAuthorizationController,
        didCompleteWithError error: Error
    ) {
        if let authError = error as? ASAuthorizationError, authError.code == .canceled {
            finish(.failure(PasskeyError.cancelled))
            return
        }
        finish(.failure(PasskeyError.failed(error.localizedDescription)))
    }
}

extension PasskeyService: ASAuthorizationControllerPresentationContextProviding {
    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let window = scenes.flatMap(\.windows).first(where: { $0.isKeyWindow }) {
            return window
        }
        if let scene = scenes.first {
            return ASPresentationAnchor(windowScene: scene)
        }
        return ASPresentationAnchor()
    }
}