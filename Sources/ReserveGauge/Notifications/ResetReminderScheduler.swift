import Foundation
import UserNotifications

@MainActor protocol ResetReminderCenter {
    func pendingNotificationRequests() async -> [UNNotificationRequest]
    func removePendingNotificationRequests(withIdentifiers identifiers: [String])
    func add(_ request: UNNotificationRequest) async throws
}
extension UNUserNotificationCenter: ResetReminderCenter {}

/// Reset reminders belong to an exact quota window or remembered account/window.
/// One writer serialises notification-centre reads and writes across refreshes.
@MainActor
final class ResetReminderScheduler {
    struct Reminder {
        var id: String
        var deadline: Date
        var title: String
        var body: String
    }
    private let center: ResetReminderCenter
    private var next: [Reminder]?
    private var worker: Task<Void, Never>?

    init(center: ResetReminderCenter) { self.center = center }

    @discardableResult
    func replace(with reminders: [Reminder]) -> Task<Void, Never> {
        next = reminders
        if let worker { return worker }
        let task = Task { await reconcile() }
        worker = task
        return task
    }

    private func reconcile() async {
        defer { worker = nil }
        while let requested = next {
            next = nil
            let pending = await center.pendingNotificationRequests()
            guard next == nil else { continue } // A fresher plan arrived during the read.
            let now = Date()
            let future = requested.filter { $0.deadline > now }
            let deadlines = Dictionary(future.map { ($0.id, $0.deadline.timeIntervalSince1970) },
                                       uniquingKeysWith: { _, newer in newer })
            let stale = pending.compactMap { request -> String? in
                let id = request.identifier
                guard id.hasPrefix("scheduled-"), id.hasSuffix("-reset") else { return nil }
                // Withdraw an obsolete deadline even if adding its replacement later fails.
                guard let desired = deadlines[id], request.content.userInfo["resetAt"] as? Double == desired
                else { return id }
                return nil
            }
            if !stale.isEmpty { center.removePendingNotificationRequests(withIdentifiers: stale) }

            for reminder in future {
                if next != nil { break } // Finish any in-flight add before applying its replacement.
                let deadline = reminder.deadline.timeIntervalSince1970
                if pending.contains(where: {
                    $0.identifier == reminder.id && $0.content.userInfo["resetAt"] as? Double == deadline
                }) { continue }
                guard let delay = Self.delay(resetAt: reminder.deadline, now: Date()) else { continue }
                let content = UNMutableNotificationContent()
                content.title = reminder.title
                content.body = reminder.body
                content.userInfo = ["resetAt": deadline]
                let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
                try? await center.add(.init(identifier: reminder.id, content: content, trigger: trigger))
            }
        }
    }

    nonisolated static func delay(resetAt: Date, now: Date) -> TimeInterval? {
        let delay = resetAt.timeIntervalSince(now)
        return delay > 0 ? delay : nil
    }
}
