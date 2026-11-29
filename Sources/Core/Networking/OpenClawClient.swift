import Foundation

/// OpenClaw 网关 + 伴生 Bridge 的 HTTP 客户端。
/// 聊天走 `/v1/chat/completions` 的 SSE 流；文件走 Bridge 的 multipart 上传。
struct OpenClawClient {
    let session: URLSession
    var retryPolicy: RetryPolicy = .default

    init(session: URLSession = SessionFactory.make()) {
        self.session = session
    }

    // MARK: - 健康检查

    func health(settings: AppSettings, timeout: TimeInterval = 4) async throws -> GatewayHealth {
        guard let url = settings.healthURL else {
            throw AppError.invalidConfiguration("网关地址无效")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.httpMethod = "GET"
        let (data, response) = try await session.data(for: request)
        try Self.validate(response: response, data: data)
        do {
            return try JSONDecoder().decode(GatewayHealth.self, from: data)
        } catch {
            throw AppError.decoding("health 响应格式异常")
        }
    }

    // MARK: - 模型/agent 列表

    /// 兼容各种“复制方式”得到的令牌：JSON 引号、转义反斜杠、Bearer 前缀、换行、零宽字符
    /// 都会导致网关回 401，这里统一清洗
    static func normalizedToken(_ raw: String) -> String {
        var text = raw
        text = text.replacingOccurrences(of: "\u{200B}", with: "")
        text = text.replacingOccurrences(of: "\u{FEFF}", with: "")
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("authorization:") {
            text = String(text.dropFirst("authorization:".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if text.lowercased().hasPrefix("bearer") {
            text = String(text.dropFirst("bearer".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`\\"))
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func listAgentTargets(settings: AppSettings, token: String) async throws -> [String] {
        guard let url = settings.modelsURL else {
            throw AppError.invalidConfiguration("网关地址无效")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        try Self.validate(response: response, data: data)
        let decoded = try JSONDecoder().decode(ModelsResponse.self, from: data)
        return decoded.data.map(\.id)
    }

    // MARK: - 流式聊天

    /// 建立流式请求并返回语义化事件流。首字节前失败会按 RetryPolicy 重试。
    func streamChat(
        settings: AppSettings,
        token: String,
        conversationID: UUID,
        messages: [ChatMessage]
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard let url = settings.chatCompletionsURL else {
                        throw AppError.invalidConfiguration("网关地址无效")
                    }
                    let body = try Self.makeBody(settings: settings, conversationID: conversationID, messages: messages)
                    var attempt = 0

                    while true {
                        attempt += 1
                        do {
                            try await self.runStream(
                                url: url,
                                token: token,
                                body: body,
                                settings: settings,
                                continuation: continuation
                            )
                            break
                        } catch is CancellationError {
                            continuation.finish()
                            return
                        } catch {
                            if !self.retryPolicy.shouldRetry(attempt: attempt, error: error) {
                                throw error
                            }
                            let delay = self.retryPolicy.delay(forAttempt: attempt)
                            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch let error as AppError {
                    continuation.yield(.failed(error))
                    continuation.finish()
                } catch {
                    continuation.yield(.failed(.transport(error.localizedDescription)))
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func runStream(
        url: URL,
        token: String,
        body: Data,
        settings: AppSettings,
        continuation: AsyncThrowingStream<ChatStreamEvent, Error>.Continuation
    ) async throws {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = 120
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let (bytes, response) = try await session.bytes(for: request)

        guard let http = response as? HTTPURLResponse else {
            throw AppError.transport("无 HTTP 响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            var buffer = Data()
            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count > 8 * 1024 { break }
            }
            throw Self.mapHTTPFailure(status: http.statusCode, data: buffer, response: http)
        }

        var parser = SSEParser()
        var sawDone = false
        var didEmitFinish = false
        var didEmitStarted = false

        /// 处理单个 SSE 事件；返回 true 表示已收到 [DONE]
        func handle(_ event: SSEEvent) throws -> Bool {
            if event.data == SSEParser.doneMarker {
                sawDone = true
                if !didEmitFinish {
                    continuation.yield(.finished(finishReason: nil))
                    didEmitFinish = true
                }
                return true
            }
            guard !event.data.isEmpty, let payload = event.data.data(using: .utf8) else { return false }
            guard let chunk = try? JSONDecoder().decode(ChatCompletionChunk.self, from: payload) else {
                return false
            }
            if let errorBody = chunk.error {
                throw AppError.server(code: 200, message: errorBody.message ?? "网关流内返回错误")
            }
            if let id = chunk.id, !id.isEmpty, !didEmitStarted {
                didEmitStarted = true
                continuation.yield(.started(serverID: id))
            }
            guard let choice = chunk.choices?.first else { return false }
            if let reasoning = choice.delta?.reasoningContent, !reasoning.isEmpty {
                continuation.yield(.reasoningDelta(reasoning))
            }
            if let content = choice.delta?.content, !content.isEmpty {
                continuation.yield(.textDelta(content))
            }
            if let finish = choice.finishReason, !finish.isEmpty, !didEmitFinish {
                continuation.yield(.finished(finishReason: finish))
                didEmitFinish = true
            }
            return false
        }

        for try await line in bytes.lines {
            try Task.checkCancellation()
            // AsyncLineSequence 不产出空行，因此每个 data 行都要主动取走缓冲
            if let event = parser.ingest(line: line), try handle(event) { break }
            if let event = parser.drainBufferedEvent(), try handle(event) { break }
        }

        if !sawDone, !didEmitFinish {
            // 流被服务端提前关闭：交给上层决定是否提示
            continuation.yield(.finished(finishReason: "closed"))
        }
    }

    // MARK: - 请求构造

    /// 每轮只发送「最新一条用户消息」。
    ///
    /// 网关对同一个 `user` 复用同一个 agent session（OpenAI HTTP API 的 Session behavior），
    /// 上文已经保存在网关侧；再把本地整段历史塞进 `messages` 只会让每轮重复发送全部聊天记录。
    static func makeBody(settings: AppSettings, conversationID: UUID, messages: [ChatMessage]) throws -> Data {
        guard let latest = messages.last(where: { $0.role == .user }) else {
            throw AppError.invalidConfiguration("没有可发送的用户消息")
        }
        guard let latestWire = wireMessage(for: latest) else {
            throw AppError.invalidConfiguration("消息内容为空")
        }

        var finalMessages: [WireMessage] = []
        let systemPrompt = settings.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !systemPrompt.isEmpty {
            finalMessages.append(WireMessage(role: "system", content: .text(systemPrompt)))
        }
        finalMessages.append(latestWire)

        let request = ChatCompletionRequest(
            model: settings.modelTarget,
            user: settings.conversationUser(for: conversationID),
            stream: settings.streamingEnabled,
            messages: finalMessages,
            maxTokens: settings.maxTokens,
            temperature: settings.temperature,
            streamOptions: settings.streamingEnabled ? .init(includeUsage: true) : nil
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return try encoder.encode(request)
    }

    private static func wireMessage(for message: ChatMessage) -> WireMessage? {
        switch message.role {
        case .system:
            return WireMessage(role: "system", content: .text(message.text))
        case .assistant:
            guard !message.text.isEmpty else { return nil }
            return WireMessage(role: "assistant", content: .text(message.text))
        case .user:
            var parts: [WirePart] = []
            let trimmed = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { parts.append(.text(trimmed)) }
            for attachment in message.attachments {
                if attachment.isImage, let dataURL = Self.imageDataURL(for: attachment) {
                    parts.append(.image(dataURL: dataURL))
                } else if let remote = attachment.remotePath {
                    parts.append(.text("【附件】\(attachment.fileName) 已上传至：\(remote)"))
                }
            }
            guard let first = parts.first else { return nil }
            if parts.count == 1, first.type == "text", let text = first.text {
                // 只有文本分片时用字符串形式，兼容性最好
                return WireMessage(role: "user", content: .text(text))
            }
            return WireMessage(role: "user", content: .parts(parts))
        }
    }

    private static func imageDataURL(for attachment: ChatAttachment) -> String? {
        guard let path = attachment.localPath,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              data.count <= 10 * 1024 * 1024 else { return nil }
        return "data:\(attachment.mimeType);base64,\(data.base64EncodedString())"
    }

    // MARK: - 错误映射

    static func validate(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw AppError.transport("无 HTTP 响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw mapHTTPFailure(status: http.statusCode, data: data, response: http)
        }
    }

    static func mapHTTPFailure(status: Int, data: Data, response: HTTPURLResponse?) -> AppError {
        let message: String = {
            if let envelope = try? JSONDecoder().decode(OpenAIErrorEnvelope.self, from: data),
               let text = envelope.error.message, !text.isEmpty {
                return text
            }
            if let text = String(data: data, encoding: .utf8), !text.isEmpty {
                return String(text.prefix(300))
            }
            return HTTPURLResponse.localizedString(forStatusCode: status)
        }()

        switch status {
        case 401, 403:
            return .unauthorized(message)
        case 429:
            let retryAfter = response?.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            return .rateLimited(retryAfter: retryAfter)
        default:
            return .server(code: status, message: message)
        }
    }
}