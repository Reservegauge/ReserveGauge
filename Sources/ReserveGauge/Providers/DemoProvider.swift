import Foundation

/// Generates realistic synthetic history so the full UI + forecast engine can
/// be reviewed before any live integration exists.
final class DemoProvider: UsageProvider {
    let provider: Provider
    var isAvailable: Bool { true }
    var health: ProviderHealth {
        ProviderHealth(state: .demo, detail: "Synthetic data", lastUpdate: Date(), lastError: nil)
    }

    init(provider: Provider) {
        self.provider = provider
    }

    func currentSnapshots() -> [UsageSnapshot] {
        Self.history(for: provider, now: Date())
    }

    // MARK: - Synthetic series

    /// Modest synthetic daily token totals for the demo's Daily-usage panel, so
    /// the spend estimate stays believable (a few M/day, not the user's real logs).
    static func dailySeries(_ provider: Provider, days: Int) -> [(day: String, tokens: Int)] {
        let labels = ["04", "05", "06", "07", "08", "09", "10"]
        let codex = [9, 6, 14, 7, 12, 8, 5], claude = [12, 15, 9, 18, 11, 14, 10]
        let base = provider == .codex ? codex : claude
        let n = min(days, base.count)
        return (0..<n).map { (labels[$0], base[$0] * 1_000_000) }
    }

    /// Build a full historical + current series for both windows of a provider.
    static func history(for provider: Provider, now: Date) -> [UsageSnapshot] {
        switch provider {
        case .codex:
            return fiveHourSeries(
                provider: .codex, now: now,
                currentUsed: 22, resetInMinutes: 200,
                model: "gpt-5.5", modelDisplay: "GPT-5.5",
                effort: "medium", speed: "standard", plan: "Pro"
            ) + longSeries(
                // .sevenDay (not .weekly) so it matches the default focused
                // window and the detail chart is populated.
                provider: .codex, window: .sevenDay, now: now,
                currentUsed: 34, durationMins: 10080, elapsedDays: 3.2,
                model: "gpt-5.5", modelDisplay: "GPT-5.5",
                effort: "medium", speed: "standard", plan: "Pro"
            )
        case .claude:
            return fiveHourSeries(
                provider: .claude, now: now,
                currentUsed: 28, resetInMinutes: 168,
                model: "claude-opus-4-8", modelDisplay: "Opus 4.8",
                effort: "medium", speed: nil, plan: "Max"
            ) + longSeries(
                provider: .claude, window: .sevenDay, now: now,
                currentUsed: 41, durationMins: 10080, elapsedDays: 3.4,
                model: "claude-opus-4-8", modelDisplay: "Opus 4.8",
                effort: "medium", speed: nil, plan: "Max"
            )
        case .grok:
            // ponytail: monthly-only demo series so the Grok card renders in demo.
            return longSeries(
                provider: .grok, window: .monthly, now: now,
                currentUsed: 18, durationMins: 43200, elapsedDays: 6,
                model: "", modelDisplay: "",
                effort: nil, speed: nil, plan: "Credits"
            )
        case .copilot:
            // ponytail: monthly premium-request demo series so the card renders in demo.
            return longSeries(
                provider: .copilot, window: .monthly, now: now,
                currentUsed: 46, durationMins: 43200, elapsedDays: 11,
                model: "", modelDisplay: "",
                effort: nil, speed: nil, plan: "Pro"
            )
        case .antigravity:
            return fiveHourSeries(
                provider: .antigravity, now: now,
                currentUsed: 25, resetInMinutes: 185,
                model: "", modelDisplay: "",
                effort: nil, speed: nil, plan: "Antigravity",
                limitId: "antigravity:gemini models:5h",
                limitName: "Gemini Models"
            ) + longSeries(
                provider: .antigravity, window: .weekly, now: now,
                currentUsed: 36, durationMins: 10080, elapsedDays: 3.1,
                model: "", modelDisplay: "",
                effort: nil, speed: nil, plan: "Antigravity",
                limitId: "antigravity:gemini models:weekly",
                limitName: "Gemini Models"
            )
        }
    }

    /// 5-hour window: samples every 10 minutes over the last ~2h, ramping up to
    /// `currentUsed`, with a small recent acceleration so forecasts are non-trivial.
    private static func fiveHourSeries(
        provider: Provider, now: Date,
        currentUsed: Double, resetInMinutes: Double,
        model: String, modelDisplay: String,
        effort: String?, speed: String?, plan: String,
        limitId: String? = nil, limitName: String? = nil
    ) -> [UsageSnapshot] {
        let resetAt = now.addingTimeInterval(resetInMinutes * 60)
        let duration: Double = 300
        let windowStart = resetAt.addingTimeInterval(-duration * 60)

        // Sample points (minutes-ago, used%). Hand-tuned ramp ending at currentUsed.
        let elapsedMin = now.timeIntervalSince(windowStart) / 60
        let span = min(elapsedMin, 120)   // show up to last 2h of activity
        let steps = 13
        var snaps: [UsageSnapshot] = []
        for i in 0..<steps {
            let frac = Double(i) / Double(steps - 1)            // 0...1
            let minutesAgo = span * (1 - frac)
            let ts = now.addingTimeInterval(-minutesAgo * 60)
            // Ease-in ramp: slow early, faster recently.
            let used = currentUsed * pow(frac, 0.78)
            snaps.append(UsageSnapshot(
                provider: provider, timestamp: ts, windowKind: .fiveHour,
                usedPercent: (used * 10).rounded() / 10,
                resetAt: resetAt, windowDurationMins: duration,
                limitId: limitId ?? "\(provider.rawValue)-5h", limitName: limitName ?? "5-hour limit",
                modelId: model, modelDisplayName: modelDisplay,
                effortLevel: effort, thinkingEnabled: provider == .claude ? true : nil,
                speedMode: speed, planType: plan,
                source: "demo", sourceConfidence: .high
            ))
        }
        return snaps
    }

    /// Long window (weekly/7d): samples across the last few days.
    private static func longSeries(
        provider: Provider, window: WindowKind, now: Date,
        currentUsed: Double, durationMins: Double, elapsedDays: Double,
        model: String, modelDisplay: String,
        effort: String?, speed: String?, plan: String,
        limitId: String? = nil, limitName: String? = nil
    ) -> [UsageSnapshot] {
        // Respect the series duration, including 30-day monthly sample quotas.
        let resetAt = now.addingTimeInterval(durationMins * 60 - elapsedDays * 86_400)
        let steps = 10
        var snaps: [UsageSnapshot] = []
        for i in 0..<steps {
            let frac = Double(i) / Double(steps - 1)
            let ts = now.addingTimeInterval(-(elapsedDays * 86_400) * (1 - frac))
            let used = currentUsed * frac
            snaps.append(UsageSnapshot(
                provider: provider, timestamp: ts, windowKind: window,
                usedPercent: (used * 10).rounded() / 10,
                resetAt: resetAt, windowDurationMins: durationMins,
                limitId: limitId ?? "\(provider.rawValue)-\(window.rawValue)", limitName: limitName ?? window.longName,
                modelId: model, modelDisplayName: modelDisplay,
                effortLevel: effort, thinkingEnabled: provider == .claude ? true : nil,
                speedMode: speed, planType: plan,
                source: "demo", sourceConfidence: .high
            ))
        }
        return snaps
    }
}
