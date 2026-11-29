import Foundation
import UniformTypeIdentifiers

/// 附件暂存与上传。
/// - 选中的文件先复制到沙盒（原始 URL 可能来自 iCloud/其它 App，随时失效）
/// - 上传走 Bridge，落到 Mac 的 OpenClaw 工作区，聊天里用路径引用
struct AttachmentService {
    static let maxFileSize = 25 * 1024 * 1024
    static let maxAttachmentCount = 5

    enum AttachmentError: LocalizedError {
        case tooLarge(String)
        case tooMany
        case copyFailed(String)
        case bridgeMissing

        var errorDescription: String? {
            switch self {
            case .tooLarge(let name): return "\(name) 超过 25MB 上限"
            case .tooMany: return "最多同时添加 \(AttachmentService.maxAttachmentCount) 个附件"
            case .copyFailed(let detail): return "文件暂存失败：\(detail)"
            case .bridgeMissing: return "文件上传需要配置 Bridge，或改用 Passkey 登录"
            }
        }
    }

    private let fileManager = FileManager.default

    var stagingDirectory: URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let dir = base.appendingPathComponent("Attachments", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func stage(url: URL) throws -> ChatAttachment {
        let needsScope = url.startAccessingSecurityScopedResource()
        defer { if needsScope { url.stopAccessingSecurityScopedResource() } }

        let name = url.lastPathComponent
        let size = (try? fileManager.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        guard size <= Self.maxFileSize else { throw AttachmentError.tooLarge(name) }

        let target = stagingDirectory.appendingPathComponent("\(UUID().uuidString)-\(name)")
        do {
            try fileManager.copyItem(at: url, to: target)
        } catch {
            throw AttachmentError.copyFailed(error.localizedDescription)
        }

        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        return ChatAttachment(
            fileName: name,
            mimeType: mime,
            byteSize: size,
            localPath: target.path
        )
    }

    func stageImageData(_ data: Data, suggestedName: String) throws -> ChatAttachment {
        guard data.count <= Self.maxFileSize else { throw AttachmentError.tooLarge(suggestedName) }
        let ext = suggestedName.contains(".") ? (suggestedName as NSString).pathExtension : "jpeg"
        let name = suggestedName.contains(".") ? suggestedName : "\(suggestedName).\(ext)"
        let target = stagingDirectory.appendingPathComponent("\(UUID().uuidString)-\(name)")
        do {
            try data.write(to: target, options: .atomic)
        } catch {
            throw AttachmentError.copyFailed(error.localizedDescription)
        }
        let mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? "image/jpeg"
        return ChatAttachment(fileName: name, mimeType: mime, byteSize: data.count, localPath: target.path)
    }

    /// 上传到 Bridge；返回带 remotePath 的附件
    func upload(
        _ attachment: ChatAttachment,
        settings: AppSettings,
        bridgeSessionToken: String,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> ChatAttachment {
        guard let localPath = attachment.localPath else { return attachment }
        guard let baseURL = settings.bridgeURL, !settings.bridgeBaseURL.isEmpty else {
            throw AttachmentError.bridgeMissing
        }
        let uploaded = try await BridgeClient().upload(
            fileURL: URL(fileURLWithPath: localPath),
            fileName: attachment.fileName,
            mimeType: attachment.mimeType,
            baseURL: baseURL,
            sessionToken: bridgeSessionToken,
            progress: onProgress
        )
        var updated = attachment
        updated.remotePath = uploaded.path
        updated.state = .uploaded
        updated.progress = 1
        return updated
    }

    func deleteStagedFile(_ attachment: ChatAttachment) {
        guard let path = attachment.localPath else { return }
        try? fileManager.removeItem(atPath: path)
    }
}