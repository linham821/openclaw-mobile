import Foundation
import Network

/// 监听系统网络路径变化（Wi-Fi/蜂窝切换、Tailscale 隧道重建），
/// 上层据此触发重连与探针，而不是靠定时轮询硬撑。
final class NetworkMonitor {
    enum PathState: Equatable {
        case satisfied(isExpensive: Bool)
        case unsatisfied
        case requiresConnection
    }

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.openclaw.mobile.network-monitor")
    private var handlers: [UUID: (PathState) -> Void] = [:]
    private var latest: PathState = .unsatisfied
    private let lock = NSLock()

    func start() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let state: PathState
            switch path.status {
            case .satisfied:
                state = .satisfied(isExpensive: path.isExpensive)
            case .requiresConnection:
                state = .requiresConnection
            case .unsatisfied:
                state = .unsatisfied
            @unknown default:
                state = .unsatisfied
            }
            self.lock.lock()
            self.latest = state
            let snapshot = Array(self.handlers.values)
            self.lock.unlock()
            snapshot.forEach { $0(state) }
        }
        monitor.start(queue: queue)
    }

    func stop() {
        monitor.cancel()
    }

    var current: PathState {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    @discardableResult
    func observe(_ handler: @escaping (PathState) -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        handlers[id] = handler
        let snapshot = latest
        lock.unlock()
        handler(snapshot)
        return id
    }

    func remove(_ id: UUID) {
        lock.lock()
        handlers[id] = nil
        lock.unlock()
    }
}