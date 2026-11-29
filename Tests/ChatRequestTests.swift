import XCTest
@testable import OpenClawMobile

final class ChatRequestTests: XCTestCase {
    // MARK: - 令牌清洗（登录 401 的常见来源）

    func testNormalizedTokenStripsQuotesBearerAndInvisibleChars() {
        XCTAssertEqual(OpenClawClient.normalizedToken("  \"abc123\"  "), "abc123")
        XCTAssertEqual(OpenClawClient.normalizedToken("Bearer abc123\n"), "abc123")
        XCTAssertEqual(OpenClawClient.normalizedToken("authorization: Bearer abc123"), "abc123")
        XCTAssertEqual(OpenClawClient.normalizedToken("\\\"abc123\\\""), "abc123")
        XCTAssertEqual(OpenClawClient.normalizedToken("abc\u{200B}123\u{FEFF}"), "abc123")
    }

    private func decode(_ data: Data) throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: data)
        return try XCTUnwrap(object as? [String: Any])
    }

    func testWriterUsesAgentTargetAndConversationSession() throws {
        var settings = AppSettings()
        settings.agentID = "coordinator"
        settings.streamingEnabled = true
        settings.systemPrompt = ""
        let conversationID = UUID()
        let messages = [ChatMessage(role: .user, text: "你好")]

        let body = try OpenClawClient.makeBody(settings: settings, conversationID: conversationID, messages: messages)
        let json = try decode(body)

        XCTAssertEqual(json["model"] as? String, "openclaw/coordinator")
        XCTAssertEqual(json["user"] as? String, "conv:\(conversationID.uuidString.lowercased())")
        XCTAssertEqual(json["stream"] as? Bool, true)
        XCTAssertEqual(json["max_tokens"] as? Int, settings.maxTokens)

        let wireMessages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        XCTAssertEqual(wireMessages.count, 1)
        XCTAssertEqual(wireMessages[0]["role"] as? String, "user")
        XCTAssertEqual(wireMessages[0]["content"] as? String, "你好")
    }

    func testSystemPromptIsPrepended() throws {
        var settings = AppSettings()
        settings.systemPrompt = "用中文回答"
        let body = try OpenClawClient.makeBody(
            settings: settings,
            conversationID: UUID(),
            messages: [ChatMessage(role: .user, text: "hi")]
        )
        let json = try decode(body)
        let wireMessages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        XCTAssertEqual(wireMessages.first?["role"] as? String, "system")
        XCTAssertEqual(wireMessages.first?["content"] as? String, "用中文回答")
    }

    func testEmptyAssistantPlaceholderIsDropped() throws {
        let body = try OpenClawClient.makeBody(
            settings: AppSettings(),
            conversationID: UUID(),
            messages: [
                ChatMessage(role: .user, text: "第一问"),
                ChatMessage(role: .assistant, text: ""),
            ]
        )
        let json = try decode(body)
        let wireMessages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        XCTAssertEqual(wireMessages.count, 1)
    }

    func testOnlyLatestUserMessageIsSent() throws {
        // 网关按 `user` 复用 agent session，历史不应随每轮重复发送
        let body = try OpenClawClient.makeBody(
            settings: AppSettings(),
            conversationID: UUID(),
            messages: [
                ChatMessage(role: .user, text: "第一问"),
                ChatMessage(role: .assistant, text: "第一答"),
                ChatMessage(role: .user, text: "第二问"),
            ]
        )
        let json = try decode(body)
        let wireMessages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        XCTAssertEqual(wireMessages.count, 1)
        XCTAssertEqual(wireMessages[0]["content"] as? String, "第二问")
    }

    func testDocumentAttachmentBecomesPathHint() throws {
        let attachment = ChatAttachment(
            fileName: "需求.pdf",
            mimeType: "application/pdf",
            byteSize: 1024,
            remotePath: "/Users/me/.openclaw/workspace/mobile-uploads/abc.pdf"
        )
        let body = try OpenClawClient.makeBody(
            settings: AppSettings(),
            conversationID: UUID(),
            messages: [ChatMessage(role: .user, text: "看下附件", attachments: [attachment])]
        )
        let json = try decode(body)
        let wireMessages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        let parts = try XCTUnwrap(wireMessages[0]["content"] as? [[String: Any]])
        XCTAssertEqual(parts.count, 2)
        let text = parts.compactMap { $0["text"] as? String }.joined()
        XCTAssertTrue(text.contains("需求.pdf"))
        XCTAssertTrue(text.contains("/Users/me/.openclaw/workspace/mobile-uploads/abc.pdf"))
    }

    func testNonStreamingOmitsStreamOptions() throws {
        var settings = AppSettings()
        settings.streamingEnabled = false
        let body = try OpenClawClient.makeBody(
            settings: settings,
            conversationID: UUID(),
            messages: [ChatMessage(role: .user, text: "hi")]
        )
        let json = try decode(body)
        XCTAssertEqual(json["stream"] as? Bool, false)
        XCTAssertNil(json["stream_options"])
    }
}