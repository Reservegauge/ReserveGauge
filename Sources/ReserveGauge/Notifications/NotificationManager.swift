import Foundation
import UserNotifications

/// Local notifications for burn/pace thresholds. Permission is requested only
/// when the user enables alerts. Cooldown is enforced per provider/window/status.
final class NotificationManager {
    static let shared = NotificationManager()

    private var lastFired: [String: Date] = [:]

    @MainActor private lazy var resetScheduler = ResetReminderScheduler(center: UNUserNotificationCenter.current())

    private init() {}

    /// UNUserNotificationCenter *aborts* (not a catchable throw) when the process
    /// has no app bundle — e.g. an unbundled CLI/debug binary. A normal signed
    /// .app always has a bundle id, so this guards every entry point to make
    /// toggling alerts crash-proof regardless of how the binary was launched.
    private var isAvailable: Bool { Bundle.main.bundleIdentifier != nil }

    func requestAuthorizationIfNeeded() {
        guard isAvailable else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// Evaluate forecasts/pace and fire notifications respecting thresholds + cooldown.
    /// Alerts off when disabled, in demo, or snoozed ("done for the day").
    private func muted(_ settings: AppSettings, now: Date = Date()) -> Bool {
        if !settings.notificationsEnabled || settings.demoMode { return true }
        if let until = settings.notificationsSnoozedUntil, now < until { return true }
        return false
    }

    struct WindowWarning {
        var forecast: ForecastResult
        var label: String
        var pace: PaceResult?
        var keyPrefix: String? = nil
    }

    static func eligibleForWarnings(_ reading: UsageSnapshot, health: ProviderHealth?, now: Date) -> Bool {
        health?.state == .connected && health?.lastUpdate != nil && reading.sourceConfidence != .low
            && (0...3600).contains(now.timeIntervalSince(reading.timestamp))
    }

    struct PendingWarning: Equatable {
        var key: String
        var cooldown: TimeInterval
        var title: String
        var body: String
    }

    func evaluate(warnings: [WindowWarning], settings: AppSettings, now: Date = Date()) {
        guard !muted(settings, now: now) else { return }
        for item in Self.pendingWarnings(warnings, settings: settings, now: now) {
            fire(key: item.key, cooldown: item.cooldown, title: item.title, body: item.body)
        }
    }

    static func pendingWarnings(_ warnings: [WindowWarning], settings: AppSettings, now: Date = Date()) -> [PendingWarning] {
        let t = settings.notificationThresholds
        let cooldown = settings.notificationCooldownMinutes * 60
        var pending: [PendingWarning] = []

        for warning in warnings {
            let f = warning.forecast, window = warning.label
            let long = [.weekly, .sevenDay, .monthly].contains(f.windowKind)
            let baseKey = warning.keyPrefix ?? f.id
            let fiveHourKey = warning.keyPrefix ?? "\(f.provider.rawValue)-5h"
            let titleScope = warning.keyPrefix != nil ? "\(window) " : ""
            guard f.status != .noData, f.status != .unknown,
                  let reset = f.resetAt, reset > now else { continue }
            if f.windowKind == .fiveHour, f.currentUsedPercent >= t.fiveHourUsageAbove {
                pending.append(PendingWarning(
                    key: "\(fiveHourKey)-usage", cooldown: cooldown,
                    title: "\(f.provider.displayName) \(window) usage high",
                    body: "5h usage is above \(Int(t.fiveHourUsageAbove))% (now \(NumberFormatting.percent(f.currentUsedPercent)))."))
            }
            guard f.status != .limited else { continue }
            if f.windowKind == .fiveHour, let proj = f.projectedUsedAtReset, proj >= t.fiveHourForecastAbove {
                pending.append(PendingWarning(
                    key: "\(fiveHourKey)-forecast", cooldown: cooldown,
                    title: "\(f.provider.displayName) \(titleScope)burn rate high",
                    body: "At your \(f.basis.shortLabel) pace, projected \(NumberFormatting.percent(proj)) at reset."))
            }
            if long, let end = f.projectedUsedAtReset, end >= t.weeklyProjectedAbove {
                pending.append(PendingWarning(
                    key: "\(baseKey)-proj", cooldown: cooldown,
                    title: "\(f.provider.displayName) \(window) pace warning",
                    body: "Projected finish \(NumberFormatting.percent(end))."))
            }
            if let body = Self.runOutWarning(f, now: now, fiveHourLead: t.timeToLimitUnderMinutes * 60) {
                let key = long ? "\(baseKey)-runout-\(Int(now.timeIntervalSince1970 / 86_400))" : "\(baseKey)-ttl"
                pending.append(PendingWarning(
                    key: key, cooldown: long ? 18 * 3600 : cooldown,
                    title: "\(f.provider.displayName) \(window) limit forecast", body: body))
            }
            if let pace = warning.pace, pace.paceDelta >= t.weeklyPaceAbovePoints {
                pending.append(PendingWarning(
                    key: "\(baseKey)-pace", cooldown: cooldown,
                    title: "\(f.provider.displayName) above \(window) pace",
                    body: "You are \(NumberFormatting.signedPoints(pace.paceDelta)) above ideal pace."))
            }
        }
        return pending
    }

    /// Notification thresholds govern whether to warn, never when the forecast crosses.
    static func runOutWarning(_ f: ForecastResult, now: Date, fiveHourLead: TimeInterval) -> String? {
        guard f.status != .limited, f.status != .noData, f.status != .unknown,
              let out = f.runOutAt, let reset = f.resetAt, now < out, out < reset else { return nil }
        switch f.windowKind {
        case .fiveHour: guard out.timeIntervalSince(now) < fiveHourLead else { return nil }
        case .weekly, .sevenDay, .monthly: guard reset.timeIntervalSince(out) > 18 * 3600 else { return nil }
        case .unknown: return nil
        }
        return "Estimated run-out: \(TimeFormatting.clockWithDay(out, now: now)), \(TimeFormatting.countdown(reset.timeIntervalSince(out))) before reset."
    }

    /// Overage budget: warn at 80% and 100% of the user's £ budget. At most
    /// once/day per threshold (real money — worth a clear heads-up, not spam).
    func evaluateBudget(_ extra: ClaudeOAuthUsage.ExtraUsage?, settings: AppSettings, now: Date = Date()) {
        guard !muted(settings, now: now), let extra, extra.enabled,
              let frac = extra.budgetFractionGBP(settings.extraUsageBudgetGBP) else { return }
        let cap = settings.extraUsageBudgetGBP
        let day = Int(now.timeIntervalSince1970 / 86_400)
        let money = extra.formatted(extra.usedAmount)
        if frac >= 1 {
            fire(key: "overage-100-\(day)", cooldown: 18 * 3600,
                 title: "Overage budget reached",
                 body: "Claude overage spend is \(money) — at/over your £\(Int(cap)) budget.")
        } else if frac >= 0.8 {
            fire(key: "overage-80-\(day)", cooldown: 18 * 3600,
                 title: "Overage budget at \(Int((frac * 100).rounded()))%",
                 body: "Claude overage spend is \(money) of your £\(Int(cap)) budget.")
        }
    }

    /// Weekly recap, fired Sunday evening once.
    func weeklyRecap(text: String, settings: AppSettings, now: Date = Date()) {
        guard !muted(settings, now: now), !text.isEmpty else { return }
        let cal = Calendar.current
        guard cal.component(.weekday, from: now) == 1,
              (18...21).contains(cal.component(.hour, from: now)) else { return }
        let week = cal.component(.weekOfYear, from: now)
        fire(key: "weekly-recap-\(week)", cooldown: 6 * 3600,
             title: "Your week in AI usage", body: text)
    }

    struct AntigravityResetReminder {
        var id: String
        var label: String
        var resetAt: Date
    }

    /// Submit one complete plan: a missing window/deadline cancels just its own
    /// request, even if the provider still has another current or remembered quota.
    @MainActor
    func evaluateResets(forecasts: [ForecastResult], accounts: [RememberedAccount], settings: AppSettings,
                        antigravityResets: [AntigravityResetReminder] = []) {
        guard isAvailable else { return }
        let now = Date()
        var reminders: [ResetReminderScheduler.Reminder] = []
        if !muted(settings, now: now), settings.notifyOnReset {
            for f in forecasts where settings.enabledProviders.contains(f.provider) && f.provider != .antigravity {
                guard let reset = f.resetAt else { continue }
                let window = f.windowKind == .fiveHour ? "5-hour" : f.windowKind.displayName
                reminders.append(.init(id: "scheduled-\(f.provider.rawValue)-\(f.windowKind.rawValue)-reset",
                                       deadline: reset, title: "\(f.provider.displayName) expected reset is due",
                                       body: "Open ReserveGauge to refresh your \(window) usage."))
            }
            if settings.enabledProviders.contains(.antigravity) {
                for r in antigravityResets {
                    reminders.append(.init(id: r.id,
                                           deadline: r.resetAt,
                                           title: "\(Provider.antigravity.displayName) expected reset is due",
                                           body: "Open ReserveGauge to refresh your \(r.label) usage."))
                }
            }
            for account in accounts where settings.enabledProviders.contains(account.provider) {
                for window in account.windows {
                    guard case .expected(let reset) = window.resetState(now: now) else { continue }
                    let id = Self.inactiveResetIdentifier(provider: account.provider, accountKey: account.accountKey,
                                                          window: window.windowKind)
                    reminders.append(.init(id: id, deadline: reset,
                                           title: "\(account.provider.displayName) expected reset is due",
                                           body: "Sign in to refresh usage. This reset time is based on the last reading."))
                }
            }
        }
        resetScheduler.replace(with: reminders)
    }

    static func inactiveResetIdentifier(provider: Provider, accountKey: String, window: WindowKind) -> String {
        "scheduled-inactive-\(provider.rawValue)-\(accountKey)-\(window.rawValue)-reset"
    }

    /// Fire when Claude or Codex finishes a task. Respects the standard mute
    /// guard and a short cooldown so a quick succession of turns isn't spammy.
    func agentFinished(_ provider: Provider, settings: AppSettings) {
        guard !muted(settings) else { return }
        let name = provider == .claude ? "Claude" : "Codex"
        fire(key: "agent-done-\(provider.rawValue)", cooldown: 20,
             title: "\(name) finished",
             body: "Your task is done, jump back in.")
    }

    private func fire(key: String, cooldown: TimeInterval, title: String, body: String) {
        guard isAvailable else { return }
        let now = Date()
        if let last = lastFired[key], now.timeIntervalSince(last) < cooldown { return }
        lastFired[key] = now

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: key + "-" + UUID().uuidString,
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}
