import Foundation

/// OpenAI 兼容请求/响应结构（只覆盖本应用用到的字段）
enum WireContent: Encodable {
    case text(String)
    case parts([WirePart])

    func encode(to encoder: Encoder) throws {
        switch self {
        case .text(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .parts(let parts):
            var container = encoder.singleValueContainer()
            try container.encode(parts)
        }
    }
}

struct WirePart: Encodable {
    let type: String
    var text: String? = nil
    var imageURL: ImageURL? = nil

    struct ImageURL: Encodable {
        let url: String
    }

    static func text(_ value: String) -> WirePart {
        WirePart(type: "text", text: value)
    }

    static func image(dataURL: String) -> WirePart {
        WirePart(type: "image_url", imageURL: ImageURL(url: dataURL))
    }

    enum CodingKeys: String, CodingKey {
        case type, text
        case imageURL = "image_url"
    }
}

struct WireMessage: Encodable {
    let role: String
    let content: WireContent
}

struct ChatCompletionRequest: Encodable {
    let model: String
    /// 会话键：同一对话复用同一个 user，网关据此复用 agent session
    let user: String?
    let stream: Bool
    let messages: [WireMessage]
    let maxTokens: Int?
    let temperature: Double?
    let streamOptions: StreamOptions?

    struct StreamOptions: Encodable {
        let includeUsage: Bool

        enum CodingKeys: String, CodingKey {
            case includeUsage = "include_usage"
        }
    }

    enum CodingKeys: String, CodingKey {
        case model, user, stream, messages, temperature
        case maxTokens = "max_tokens"
        case streamOptions = "stream_options"
    }
}

struct ChatCompletionChunk: Decodable {
    struct Choice: Decodable {
        struct Delta: Decodable {
            let role: String?
            let content: String?
            let reasoningContent: String?

            enum CodingKeys: String, CodingKey {
                case role, content
                case reasoningContent = "reasoning_content"
            }
        }

        let index: Int?
        let delta: Delta?
        let finishReason: String?

        enum CodingKeys: String, CodingKey {
            case index, delta
            case finishReason = "finish_reason"
        }
    }

    struct ErrorBody: Decodable {
        let message: String?
        let type: String?
    }

    let id: String?
    let choices: [Choice]?
    let error: ErrorBody?
}

struct ModelsResponse: Decodable {
    struct Model: Decodable { let id: String }
    let data: [Model]
}

struct GatewayHealth: Decodable {
    let ok: Bool
    let status: String?
}

/// 流式事件：UI 只消费这些语义化事件，不直接接触 SSE 文本
enum ChatStreamEvent: Equatable {
    case started(serverID: String)
    case textDelta(String)
    case reasoningDelta(String)
    case finished(finishReason: String?)
    case failed(AppError)
}