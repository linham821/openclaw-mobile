import Foundation

/// 轻量环形日志：只保留最近 N 条，供设置页「诊断」展示。
/// 严禁写入令牌、消息正文之外的用户隐私（日志只记事件类型与错误摘要）。
final class DiagnosticLog {
    struct Entry: Identifiable, Equatable {
        let id = UUID()
        let date: Date
        let level: Level
        let message: String

        enum Level: String {
            case info = "信息"
            case warning = "警告"
            case error = "错误"
        }
    }

    static let shared = DiagnosticLog()

    private let capacity = 200
    private var storage: [Entry] = []
    private let lock = NSLock()

    private init() {}

    func info(_ message: String) { append(.init(date: Date(), level: .info, message: message)) }
    func warning(_ message: String) { append(.init(date: Date(), level: .warning, message: message)) }
    func error(_ message: String) { append(.init(date: Date(), level: .error, message: message)) }

    var entries: [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var plainText: String {
        entries
            .map { "[\(Self.formatter.string(from: $0.date))] \($0.level.rawValue) \($0.message)" }
            .joined(separator: "\n")
    }

    func clear() {
        lock.lock()
        storage.removeAll()
        lock.unlock()
    }

    private func append(_ entry: Entry) {
        lock.lock()
        storage.append(entry)
        if storage.count > capacity { storage.removeFirst(storage.count - capacity) }
        lock.unlock()
    }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}