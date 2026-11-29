import Foundation

/// SSE 事件。当前只使用 data 字段，但保留 event/id 便于后续接网关原生协议。
struct SSEEvent: Equatable {
    var event: String?
    var id: String?
    var data: String
}

/// 增量式 SSE 解析器：逐行喂入，自动处理 \r\n、跨块拼接、注释行与 [DONE]。
/// 只做协议解析、不做语义解析，方便单元测试覆盖边界。
struct SSEParser {
    private var dataLines: [String] = []
    private var eventName: String?
    private var eventID: String?
    private var sawAnyLine = false

    /// 喂入一行（不含换行符）
    mutating func ingest(line rawLine: String) -> SSEEvent? {
        var line = rawLine
        if line.hasSuffix("\r") { line.removeLast() }
        sawAnyLine = true

        if line.isEmpty {
            return flush()
        }
        if line.hasPrefix(":") {
            // 心跳/注释，忽略但不清空累积状态
            return nil
        }

        let (field, value) = Self.split(line: line)
        switch field {
        case "data":
            dataLines.append(value)
        case "event":
            eventName = value
        case "id":
            eventID = value
        case "retry":
            break
        default:
            break
        }
        return nil
    }

    /// 流结束时的收尾，保证最后一条没有空行结尾的事件不会丢
    mutating func finish() -> SSEEvent? {
        guard sawAnyLine else { return nil }
        return flush()
    }

    /// 取走已缓冲的单行事件。
    /// URLSession 的 `AsyncLineSequence` 会吞掉空行，若只按空行分帧，
    /// 所有 `data: {...}` 都会被永久缓冲；这里在每个 data 行后主动取一次。
    mutating func drainBufferedEvent() -> SSEEvent? {
        guard !dataLines.isEmpty else { return nil }
        return flush()
    }

    mutating func reset() {
        dataLines.removeAll()
        eventName = nil
        eventID = nil
        sawAnyLine = false
    }

    private mutating func flush() -> SSEEvent? {
        guard !dataLines.isEmpty || eventName != nil else {
            eventName = nil
            eventID = nil
            return nil
        }
        let data = dataLines.joined(separator: "\n")
        let event = SSEEvent(event: eventName, id: eventID, data: data)
        dataLines.removeAll()
        eventName = nil
        eventID = nil
        return event
    }

    /// 拆分 `field: value`，兼容 `field:value` 与仅 `field`
    private static func split(line: String) -> (String, String) {
        guard let colon = line.firstIndex(of: ":") else { return (line, "") }
        let field = String(line[line.startIndex..<colon])
        var value = String(line[line.index(after: colon)...])
        if value.hasPrefix(" ") { value.removeFirst() }
        return (field, value)
    }

    static let doneMarker = "[DONE]"
}