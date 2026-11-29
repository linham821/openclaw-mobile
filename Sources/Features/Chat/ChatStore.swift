import Foundation
import Observation

/// 会话消息持久化：单会话模式，重启 App 后仍能看到上下文。
/// 限制条数避免文件无限增长。
struct ChatPersistence {
    let fileURL: URL
    private let maxMessages = 200

    init(fileName: String = "chat-current.json") {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        fileURL = base.appendingPathComponent(fileName)
    }

    func load() -> ChatThread {
        guard let data = try? Data(contentsOf: fileURL),
              let thread = try? JSONDecoder().decode(ChatThread.self, from: data) else {
            return ChatThread()
        }
        return thread
    }

    func save(_ thread: ChatThread) {
        var trimmed = thread
        if trimmed.messages.count > maxMessages {
            trimmed.messages = Array(trimmed.messages.suffix(maxMessages))
        }
        guard let data = try? JSONEncoder().encode(trimmed) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}

/// 聊天主状态机：拼装消息 → 上传附件 → 建立 SSE 流 → 增量更新气泡
@MainActor
@Observable
final class ChatStore {
    private(set) var thread: ChatThread
    private(set) var isStreaming = false
    private(set) var errorMessage: String?
    private(set) var wasStopped = false
    var pendingAttachments: [ChatAttachment] = []

    private let persistence: ChatPersistence
    private let attachmentService: AttachmentService
    private var client: OpenClawClient
    private var settings: AppSettings
    private var gatewayToken: String?
    private var bridgeSessionToken: String?
    private var streamTask: Task<Void, Never>?
    private var streamingMessageID: UUID?
    /// 已收到但还没显示出来的文字：网关常常一次吐一大段，先入队再匀速放出，
    /// 避免整段回答“啪”地一次性出现
    private var revealBuffer = ""
    private var revealTask: Task<Void, Never>?

    var onAuthenticationExpired: (() -> Void)?

    init(
        settings: AppSettings,
        client: OpenClawClient,
        persistence: ChatPersistence = ChatPersistence(),
        attachmentService: AttachmentService = AttachmentService()
    ) {
        self.settings = settings
        self.client = client
        self.persistence = persistence
        self.attachmentService = attachmentService
        self.thread = persistence.load()
    }

    var canSend: Bool {
        !isStreaming && gatewayToken != nil
    }

    func configure(settings: AppSettings, client: OpenClawClient, gatewayToken: String?, bridgeSessionToken: String?) {
        self.settings = settings
        self.client = client
        self.gatewayToken = gatewayToken
        self.bridgeSessionToken = bridgeSessionToken
    }

    // MARK: - 附件

    func addAttachment(from url: URL) {
        do {
            guard pendingAttachments.count < AttachmentService.maxAttachmentCount else {
                throw AttachmentService.AttachmentError.tooMany
            }
            pendingAttachments.append(try attachmentService.stage(url: url))
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    func addImage(data: Data, suggestedName: String) {
        do {
            guard pendingAttachments.count < AttachmentService.maxAttachmentCount else {
                throw AttachmentService.AttachmentError.tooMany
            }
            pendingAttachments.append(try attachmentService.stageImageData(data, suggestedName: suggestedName))
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    func removePendingAttachment(_ id: UUID) {
        guard let index = pendingAttachments.firstIndex(where: { $0.id == id }) else { return }
        attachmentService.deleteStagedFile(pendingAttachments[index])
        pendingAttachments.remove(at: index)
    }

    // MARK: - 发送

    func send(text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isStreaming else { return }
        guard gatewayToken != nil else {
            errorMessage = "尚未完成认证，无法发送"
            onAuthenticationExpired?()
            return
        }
        guard !trimmed.isEmpty || !pendingAttachments.isEmpty else { return }

        errorMessage = nil
        wasStopped = false
        let userMessage = ChatMessage(
            role: .user,
            text: trimmed,
            attachments: pendingAttachments,
            state: .sending
        )
        let attachmentsToUpload = pendingAttachments
        pendingAttachments.removeAll()

        thread.messages.append(userMessage)
        thread.refreshTitleIfNeeded()
        persist()

        let conversationID = thread.id
        let messageIndex = thread.messages.count - 1

        streamTask = Task { [weak self] in
            guard let self else { return }
            // 1) 先上传附件（没有 Bridge 会话时保留本地图片，仅图片可随消息直传）
            var uploaded: [ChatAttachment] = []
            for attachment in attachmentsToUpload {
                if attachment.isImage && self.bridgeSessionToken == nil {
                    uploaded.append(attachment)
                    continue
                }
                guard let bridgeToken = self.bridgeSessionToken else {
                    var failed = attachment
                    failed.state = .failed
                    uploaded.append(failed)
                    continue
                }
                do {
                    let result = try await self.attachmentService.upload(
                        attachment,
                        settings: self.settings,
                        bridgeSessionToken: bridgeToken,
                        onProgress: { progress in
                            Task { @MainActor in
                                self.updateAttachmentProgress(id: attachment.id, progress: progress)
                            }
                        }
                    )
                    uploaded.append(result)
                } catch {
                    var failed = attachment
                    failed.state = .failed
                    uploaded.append(failed)
                    self.errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
            }
            guard messageIndex < self.thread.messages.count,
                  self.thread.messages[messageIndex].id == userMessage.id else { return }
            self.thread.messages[messageIndex].attachments = uploaded
            self.thread.messages[messageIndex].state = .sent
            self.persist()

            // 2) 建立流式回答
            await self.streamReply(conversationID: conversationID)
        }
    }

    /// 重新生成：丢弃最后一条助手消息后重放
    func regenerate() {
        guard !isStreaming, let lastUserIndex = thread.messages.lastIndex(where: { $0.role == .user }) else { return }
        if thread.messages.last?.role == .assistant {
            thread.messages.removeLast()
        }
        guard lastUserIndex < thread.messages.count else { return }
        errorMessage = nil
        wasStopped = false
        streamTask = Task { [weak self] in
            guard let self else { return }
            await self.streamReply(conversationID: self.thread.id)
        }
    }

    func stop() {
        streamTask?.cancel()
        streamTask = nil
        wasStopped = true
        flushReveal()
        isStreaming = false
        if let id = streamingMessageID, let index = thread.messages.firstIndex(where: { $0.id == id }) {
            thread.messages[index].state = .sent
        }
        streamingMessageID = nil
        persist()
        DiagnosticLog.shared.info("用户中止了本次生成")
    }

    func newConversation() {
        stop()
        thread = ChatThread()
        persistence.save(thread)
        errorMessage = nil
    }

    func clearError() { errorMessage = nil }

    // MARK: - 内部

    private func streamReply(conversationID: UUID) async {
        guard let token = gatewayToken else {
            onAuthenticationExpired?()
            return
        }
        let placeholder = ChatMessage(role: .assistant, text: "", state: .streaming)
        thread.messages.append(placeholder)
        streamingMessageID = placeholder.id
        isStreaming = true
        persist()

        let history = thread.messages.filter { $0.id != placeholder.id }
        var finished = false
        var finishReason: String?

        do {
            for try await event in client.streamChat(
                settings: settings,
                token: token,
                conversationID: conversationID,
                messages: history
            ) {
                if Task.isCancelled { break }
                switch event {
                case .started(let serverID):
                    updateStreamingMessage { message in
                        message.serverID = serverID
                    }
                case .textDelta(let delta):
                    enqueue(delta)
                case .reasoningDelta:
                    break
                case .finished(let reason):
                    finished = true
                    finishReason = reason
                case .failed(let error):
                    updateStreamingMessage { message in
                        message.state = .failed
                        if message.text.isEmpty {
                            message.text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                        }
                    }
                    errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    if case .unauthorized = error { onAuthenticationExpired?() }
                }
            }
        } catch is CancellationError {
            // 用户主动停止，保留已生成内容
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            updateStreamingMessage { message in
                message.state = .failed
                if message.text.isEmpty { message.text = errorMessage ?? "生成失败" }
            }
        }

        // 把已收到但还没显示的文字放完，再收尾
        await drainReveal()

        if finished {
            updateStreamingMessage { message in
                message.state = .sent
                if message.text.isEmpty, finishReason == "closed" {
                    message.text = "（网关未返回内容，请检查所配置 agent 的模型状态）"
                }
            }
        }

        if !finished, let id = streamingMessageID,
           let index = thread.messages.firstIndex(where: { $0.id == id }),
           thread.messages[index].state == .streaming {
            thread.messages[index].state = .sent
        }
        streamingMessageID = nil
        isStreaming = false
        setNeedsUIKick()
        persist()
    }

    private func setNeedsUIKick() {
        // 触发一次可观察状态变更，保证 isStreaming 的 UI（发送/停止按钮）及时刷新
        thread.updatedAt = Date()
    }

    // MARK: - 逐字放出

    private func enqueue(_ delta: String) {
        revealBuffer += delta
        startRevealLoop()
    }

    private func startRevealLoop() {
        guard revealTask == nil else { return }
        revealTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if self.revealBuffer.isEmpty { break }
                // 缓冲越大放得越快：一段 500 字的内容约 0.5~1 秒出完
                let take = max(2, min(28, (self.revealBuffer.count + 9) / 10))
                let piece = String(self.revealBuffer.prefix(take))
                self.revealBuffer.removeFirst(piece.count)
                self.updateStreamingMessage { $0.text += piece }
                try? await Task.sleep(nanoseconds: 28_000_000)
            }
            self?.revealTask = nil
        }
    }

    /// 等剩余文字出完（最多 4 秒），保证收尾时气泡内容完整
    private func drainReveal() async {
        let deadline = Date().addingTimeInterval(4)
        while !revealBuffer.isEmpty, Date() < deadline {
            if revealTask == nil { startRevealLoop() }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        flushReveal()
    }

    private func flushReveal() {
        revealTask?.cancel()
        revealTask = nil
        guard !revealBuffer.isEmpty else { return }
        let rest = revealBuffer
        revealBuffer = ""
        updateStreamingMessage { $0.text += rest }
    }

    private func updateStreamingMessage(_ mutate: (inout ChatMessage) -> Void) {
        guard let id = streamingMessageID,
              let index = thread.messages.firstIndex(where: { $0.id == id }) else { return }
        mutate(&thread.messages[index])
        thread.updatedAt = Date()
    }

    private func updateAttachmentProgress(id: UUID, progress: Double) {
        for messageIndex in thread.messages.indices {
            if let attachmentIndex = thread.messages[messageIndex].attachments.firstIndex(where: { $0.id == id }) {
                thread.messages[messageIndex].attachments[attachmentIndex].progress = progress
                thread.messages[messageIndex].attachments[attachmentIndex].state = .uploading
            }
        }
        if let index = pendingAttachments.firstIndex(where: { $0.id == id }) {
            pendingAttachments[index].progress = progress
        }
    }

    private func persist() {
        persistence.save(thread)
    }
}