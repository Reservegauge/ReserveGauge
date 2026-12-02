import Foundation

/// Pace analysis for long windows (weekly / 7-day / monthly).
enum PaceCalculator {

    static func pace(
        snapshot: UsageSnapshot,
        now: Date = Date()
    ) -> PaceResult {

        guard let resetAt = snapshot.resetAt, let mins = snapshot.windowDurationMins, mins > 0 else {
            return PaceResult(
                verdict: .noData, elapsedRatio: 0, idealUsageNow: 0,
                paceDelta: 0, projectedEnd: nil, remainingDailyAllowance: nil,
                daysRemaining: 0, summary: "Pace unavailable (no window data)."
            )
        }

        let windowStart = resetAt.addingTimeInterval(-mins * 60)
        let total = resetAt.timeIntervalSince(windowStart)
        let elapsed = now.timeIntervalSince(windowStart)
        let elapsedRatio = total > 0 ? max(0, min(1, elapsed / total)) : 0

        let idealNow = elapsedRatio * 100
        let used = snapshot.usedPercent
        let paceDelta = used - idealNow

        // Even-pacing daily budget is just 100% / window-days — derived, not set.
        let dailyTargetPercent = 100.0 / max(1, mins / 1440)
        let daysRemaining = max(resetAt.timeIntervalSince(now) / 86_400, 0.0)
        let remainingDailyAllowance = snapshot.remainingPercent / max(daysRemaining, 0.1)

        // Projected end via simple linear extrapolation of the average rate so far.
        let projectedEnd: Double? = elapsedRatio > 0.01
            ? NumberFormatting.clampPercent(used / elapsedRatio)
            : nil

        let verdict: PaceResult.Verdict
        if paceDelta > 5 { verdict = .overPace }
        else if paceDelta < -5 { verdict = .underPace }
        else { verdict = .onPace }

        let summary: String
        switch verdict {
        case .overPace:
            summary = "Over pace by \(NumberFormatting.signedPoints(paceDelta)). Daily budget ~\(NumberFormatting.percent1(dailyTargetPercent))."
        case .underPace:
            summary = "Under pace by \(NumberFormatting.signedPoints(paceDelta)). Headroom of ~\(NumberFormatting.percent(remainingDailyAllowance))/day."
        case .onPace:
            summary = "On pace. ~\(NumberFormatting.percent(remainingDailyAllowance))/day available."
        case .noData:
            summary = "Pace unavailable."
        }

        return PaceResult(
            verdict: verdict,
            elapsedRatio: elapsedRatio,
            idealUsageNow: idealNow,
            paceDelta: paceDelta,
            projectedEnd: projectedEnd,
            remainingDailyAllowance: remainingDailyAllowance,
            daysRemaining: daysRemaining,
            summary: summary
        )
    }
}
