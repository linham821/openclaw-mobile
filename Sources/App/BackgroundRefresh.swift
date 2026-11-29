import Foundation
import BackgroundTasks

/// 后台保活：iOS 不允许第三方维护长期隧道，系统级 Tailscale 由它自己的 VPN 描述文件保活；
/// 应用侧只需在系统给到的窗口内做「连通性体检 + 会话续期」，回前台即可立即恢复。
/// 这里使用 BGAppRefreshTask（低频、系统调度），不承诺秒级恢复。
final class BackgroundRefreshCoordinator {
    static let shared = BackgroundRefreshCoordinator()

    static let refreshTaskID = "com.openclaw.mobile.refresh"
    private var work: (() async -> Void)?
    private var registered = false

    private init() {}

    func register(work: @escaping () async -> Void) {
        guard !registered else { return }
        registered = true
        self.work = work
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.refreshTaskID, using: nil) { [weak self] task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            self?.handle(refreshTask)
        }
    }

    func schedule(after delay: TimeInterval = 20 * 60) {
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshTaskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: delay)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            DiagnosticLog.shared.warning("后台任务登记失败：\(error.localizedDescription)")
        }
    }

    func cancel() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.refreshTaskID)
    }

    private func handle(_ task: BGAppRefreshTask) {
        schedule()
        let running = Task {
            await work?()
            task.setTaskCompleted(success: true)
        }
        task.expirationHandler = {
            running.cancel()
        }
    }
}