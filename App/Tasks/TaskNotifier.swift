import BackgroundTasks
import Foundation
import UserNotifications

/// Notifies the user when a VPS task ends or waits for their OK while CoCode is closed.
/// iOS wakes the app for a background refresh now and then (never more often than every
/// 15 minutes, and less when the phone is busy or low on battery); each wake lists the
/// current server's tasks once and compares them with what was seen before.
@MainActor
enum TaskNotifier {
    nonisolated static let refreshID = "cocode.tasks.refresh"
    nonisolated static let enabledKey = "taskNotifications"
    private nonisolated static let seenKey = "taskNotifierSeen"
    /// Set at launch; background checks use it to reach the server.
    static weak var center: TaskCenter?

    static var enabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    /// Asks for permission to show notifications; true when allowed.
    static func requestPermission() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }

    /// Asks iOS for the next background check (when notifications are on).
    static func schedule() {
        guard enabled else { return }
        let request = BGAppRefreshTaskRequest(identifier: refreshID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    /// Records the statuses the user has seen in the app, so a check reports only changes.
    static func remember(_ tasks: [TaskSummary]) {
        let statuses = Dictionary(tasks.map { ($0.id, $0.status) }, uniquingKeysWith: { first, _ in first })
        UserDefaults.standard.set(statuses, forKey: seenKey)
    }

    /// One background check.
    static func check() async {
        schedule()
        guard enabled, let center else { return }
        let seen = UserDefaults.standard.dictionary(forKey: seenKey) as? [String: String] ?? [:]
        await center.refresh()
        guard center.lastError == nil else { return }
        for task in center.tasks {
            let before = seen[task.id]
            guard let before, before != task.status else { continue }
            let wasActive = before == "running" || before == "waiting"
            let title: String
            switch task.status {
            case "waiting": title = L.t("任务在等你确认", "A task needs your OK")
            case "done" where wasActive: title = L.t("任务完成了", "Task finished")
            case "failed" where wasActive: title = L.t("任务失败了", "Task failed")
            default: continue
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = task.title ?? task.id
            content.sound = .default
            let request = UNNotificationRequest(identifier: "task-\(task.id)-\(task.status)", content: content, trigger: nil)
            try? await UNUserNotificationCenter.current().add(request)
        }
        // The next check reports only what changed after this one.
        remember(center.tasks)
    }
}
