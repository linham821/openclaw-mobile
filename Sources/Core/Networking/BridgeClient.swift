import Foundation

/// 伴生 Bridge 的接口契约。
/// Bridge 部署在 Mac 上（tailnet 内），负责三件事：
/// 1. WebAuthn（Passkey）注册/断言校验，签发设备会话
/// 2. 用设备会话换取 OpenClaw 网关 Bearer Token（App 不保存主令牌）
/// 3. 接收文件并落到 Mac 的 OpenClaw 工作区，返回路径供聊天引用
struct BridgeClient {
    let session: URLSession

    init(session: URLSession = SessionFactory.make()) {
        self.session = session
    }

    // MARK: - 健康检查

    func health(baseURL: URL) async throws -> BridgeHealth {
        var request = URLRequest(url: baseURL.appendingPathComponent("health"))
        request.timeoutInterval = 5
        let (data, response) = try await session.data(for: request)
        try OpenClawClient.validate(response: response, data: data)
        return try JSONDecoder().decode(BridgeHealth.self, from: data)
    }

    // MARK: - Passkey 注册

    func registrationOptions(baseURL: URL, deviceName: String) async throws -> PasskeyChallenge {
        try await post(
            baseURL.appendingPathComponent("auth/register/options"),
            body: ["deviceName": deviceName],
            token: nil
        )
    }

    func verifyRegistration(baseURL: URL, challengeID: String, deviceName: String, credential: WebAuthnCredential) async throws -> BridgeSession {
        try await post(
            baseURL.appendingPathComponent("auth/register/verify"),
            body: RegisterVerifyBody(challengeId: challengeID, deviceName: deviceName, credential: credential),
            token: nil
        )
    }

    // MARK: - Passkey 登录

    func loginOptions(baseURL: URL, deviceID: String?) async throws -> PasskeyChallenge {
        try await post(
            baseURL.appendingPathComponent("auth/login/options"),
            body: LoginOptionsBody(deviceId: deviceID),
            token: nil
        )
    }

    func verifyLogin(baseURL: URL, challengeID: String, credential: WebAuthnCredential) async throws -> BridgeSession {
        try await post(
            baseURL.appendingPathComponent("auth/login/verify"),
            body: LoginVerifyBody(challengeId: challengeID, credential: credential),
            token: nil
        )
    }

    // MARK: - 会话续期与网关令牌

    func refresh(baseURL: URL, refreshToken: String) async throws -> BridgeSession {
        try await post(
            baseURL.appendingPathComponent("auth/refresh"),
            body: RefreshBody(refreshToken: refreshToken),
            token: nil
        )
    }

    func gatewayToken(baseURL: URL, sessionToken: String) async throws -> GatewayTokenResponse {
        var request = URLRequest(url: baseURL.appendingPathComponent("gateway/token"))
        request.timeoutInterval = 8
        request.setValue("Bearer \(sessionToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        try OpenClawClient.validate(response: response, data: data)
        return try JSONDecoder().decode(GatewayTokenResponse.self, from: data)
    }

    // MARK: - 文件上传

    func upload(
        fileURL: URL,
        fileName: String,
        mimeType: String,
        baseURL: URL,
        sessionToken: String,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> UploadedFile {
        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: baseURL.appendingPathComponent("files"))
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("Bearer \(sessionToken)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let bodyFile = try MultipartFileWriter.write(
            fileURL: fileURL,
            fileName: fileName,
            mimeType: mimeType,
            boundary: boundary
        )
        defer { try? FileManager.default.removeItem(at: bodyFile) }

        let delegate = UploadProgressDelegate(onProgress: progress)
        let uploadSession = URLSession(configuration: session.configuration, delegate: delegate, delegateQueue: nil)
        defer { uploadSession.finishTasksAndInvalidate() }

        let (data, response) = try await uploadSession.upload(for: request, fromFile: bodyFile)
        try OpenClawClient.validate(response: response, data: data)
        return try JSONDecoder().decode(UploadedFile.self, from: data)
    }

    // MARK: - 通用 POST

    private func post<Body: Encodable, Result: Decodable>(
        _ url: URL,
        body: Body,
        token: String?
    ) async throws -> Result {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await session.data(for: request)
        try OpenClawClient.validate(response: response, data: data)
        do {
            return try JSONDecoder().decode(Result.self, from: data)
        } catch {
            throw AppError.decoding("Bridge 响应无法解析：\(String(data: data, encoding: .utf8)?.prefix(160) ?? "")")
        }
    }
}

// MARK: - 线上数据结构

struct BridgeHealth: Decodable {
    let ok: Bool
    let version: String?
    let gatewayReachable: Bool?
    let gatewayEndpoint: String?
}

struct BridgeSession: Codable, Equatable {
    let deviceId: String
    let sessionToken: String
    let refreshToken: String?
    let expiresIn: Int?
    let gatewayToken: String?
}

struct GatewayTokenResponse: Decodable {
    let token: String
    let expiresIn: Int?
}

struct PasskeyChallenge: Decodable {
    let challengeId: String
    let rpId: String
    let challenge: String
    let userId: String?
    let userName: String?
    let displayName: String?
    let timeout: Int?
    let userVerification: String?
    let allowCredentials: [CredentialDescriptor]?
    let excludeCredentials: [CredentialDescriptor]?
}

struct CredentialDescriptor: Codable {
    let id: String
    let type: String?
    let transports: [String]?
}

struct WebAuthnCredential: Codable {
    struct Response: Codable {
        var clientDataJSON: String
        var attestationObject: String?
        var authenticatorData: String?
        var signature: String?
        var userHandle: String?
    }

    var id: String
    var rawId: String
    var type: String
    var response: Response
    var authenticatorAttachment: String?
    var clientExtensionResults: [String: String]?
}

struct UploadedFile: Codable, Equatable {
    let id: String
    let name: String
    let path: String
    let size: Int
    let mimeType: String
}

private struct RegisterVerifyBody: Encodable {
    let challengeId: String
    let deviceName: String
    let credential: WebAuthnCredential
}

private struct LoginOptionsBody: Encodable {
    let deviceId: String?
}

private struct LoginVerifyBody: Encodable {
    let challengeId: String
    let credential: WebAuthnCredential
}

private struct RefreshBody: Encodable {
    let refreshToken: String
}

// MARK: - 上传辅助

/// 把大文件拼成 multipart 请求体写入临时文件，避免把几十 MB 塞进内存
enum MultipartFileWriter {
    static func write(fileURL: URL, fileName: String, mimeType: String, boundary: String) throws -> URL {
        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("upload-\(UUID().uuidString).multipart")

        var header = "--\(boundary)\r\n"
        header += "Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n"
        header += "Content-Type: \(mimeType)\r\n\r\n"

        var trailer = "\r\n--\(boundary)\r\n"
        trailer += "Content-Disposition: form-data; name=\"fileName\"\r\n\r\n"
        trailer += "\(fileName)\r\n"
        trailer += "--\(boundary)--\r\n"

        guard FileManager.default.createFile(atPath: target.path, contents: nil) else {
            throw AppError.transport("无法创建上传临时文件")
        }
        let handle = try FileHandle(forWritingTo: target)
        defer { try? handle.close() }

        handle.write(Data(header.utf8))
        let fileHandle = try FileHandle(forReadingFrom: fileURL)
        defer { try? fileHandle.close() }
        while let chunk = try fileHandle.read(upToCount: 512 * 1024), !chunk.isEmpty {
            handle.write(chunk)
        }
        handle.write(Data(trailer.utf8))
        return target
    }
}

final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let onProgress: (@Sendable (Double) -> Void)?

    init(onProgress: (@Sendable (Double) -> Void)?) {
        self.onProgress = onProgress
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        guard totalBytesExpectedToSend > 0 else { return }
        onProgress?(min(1, Double(totalBytesSent) / Double(totalBytesExpectedToSend)))
    }
}