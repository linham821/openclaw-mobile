import Foundation

enum ChatRole: String, Codable {
    case user
    case assistant
    case system
}

enum MessageDeliveryState: String, Codable {
    case sending
    case streaming
    case sent
    case failed
}

/// 附件在客户端的生命周期：本地暂存 -> 上传中 -> 已落到 Mac 工作区
enum AttachmentState: String, Codable {
    case staged
    case uploading
    case uploaded
    case failed
}

struct ChatAttachment: Identifiable, Codable, Equatable {
    let id: UUID
    var fileName: String
    var mimeType: String
    var byteSize: Int
    /// 沙盒内暂存副本（用于重试上传与本地预览）
    var localPath: String?
    /// Bridge 返回的服务器路径，会作为文本提示写入消息
    var remotePath: String?
    var state: AttachmentState
    var progress: Double

    var isImage: Bool { mimeType.hasPrefix("image/") }

    init(
        id: UUID = UUID(),
        fileName: String,
        mimeType: String,
        byteSize: Int,
        localPath: String? = nil,
        remotePath: String? = nil,
        state: AttachmentState = .staged,
        progress: Double = 0
    ) {
        self.id = id
        self.fileName = fileName
        self.mimeType = mimeType
        self.byteSize = byteSize
        self.localPath = localPath
        self.remotePath = remotePath
        self.state = state
        self.progress = progress
    }

    var sizeDescription: String {
        ByteCountFormatter.string(fromByteCount: Int64(byteSize), countStyle: .file)
    }
}

struct ChatMessage: Identifiable, Codable, Equatable {
    let id: UUID
    var role: ChatRole
    var text: String
    var attachments: [ChatAttachment]
    var createdAt: Date
    var state: MessageDeliveryState
    /// 服务端请求 id，用于日志与排障
    var serverID: String?

    init(
        id: UUID = UUID(),
        role: ChatRole,
        text: String,
        attachments: [ChatAttachment] = [],
        createdAt: Date = Date(),
        state: MessageDeliveryState = .sent,
        serverID: String? = nil
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.attachments = attachments
        self.createdAt = createdAt
        self.state = state
        self.serverID = serverID
    }
}

struct ChatThread: Identifiable, Codable, Equatable {
    let id: UUID
    var title: String
    var messages: [ChatMessage]
    var updatedAt: Date

    init(id: UUID = UUID(), title: String = "新对话", messages: [ChatMessage] = [], updatedAt: Date = Date()) {
        self.id = id
        self.title = title
        self.messages = messages
        self.updatedAt = updatedAt
    }

    /// 首条用户消息前 20 个字作为标题，接近主流 AI 应用的行为
    mutating func refreshTitleIfNeeded() {
        guard title == "新对话",
              let first = messages.first(where: { $0.role == .user && !$0.text.isEmpty })?.text else { return }
        let trimmed = first.trimmingCharacters(in: .whitespacesAndNewlines)
        title = String(trimmed.prefix(20))
    }
}