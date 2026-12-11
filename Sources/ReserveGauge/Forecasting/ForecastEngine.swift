import Foundation

/// Turns a snapshot series into a ForecastResult, applying status rules.
enum ForecastEngine {

    static func forecast(
        provider: Provider,
        window: WindowKind,
        snapshots rawSnapshots: [UsageSnapshot],
        basis: ForecastBasis,
        now: Date = Date()
    ) -> ForecastResult {

        var allMatch = true
        var alreadySorted = true
        var prevTs = Date.distantPast
        for s in rawSnapshots {
            if s.provider != provider || s.windowKind != window || s.timestamp > now {
                allMatch = false
                break
            }
            if s.timestamp < prevTs { alreadySorted = false }
            prevTs = s.timestamp
        }
        let sorted: [UsageSnapshot]
        if allMatch {
            sorted = alreadySorted ? rawSnapshots : rawSnapshots.sorted { $0.timestamp < $1.timestamp }
        } else {
            let filtered = rawSnapshots.filter { $0.provider == provider && $0.windowKind == window && $0.timestamp <= now }
            var filteredSorted = true
            if filtered.count > 1 {
                for i in 1..<filtered.count where filtered[i].timestamp < filtered[i - 1].timestamp {
                    filteredSorted = false
                    break
                }
            }
            sorted = filteredSorted ? filtered : filtered.sorted { $0.timestamp < $1.timestamp }
        }
        let series: [UsageSnapshot] = sorted.last.map { anchor -> [UsageSnapshot] in
            let sameAll = sorted.allSatisfy { RecentQuotaForecast.sameQuota($0, as: anchor) }
            return BurnRateCalculator.latestSeries(sameAll ? sorted : sorted.filter { RecentQuotaForecast.sameQuota($0, as: anchor) })
        } ?? []

        // Base shell with whatever current state we have.
        guard let latest = series.last else {
            return ForecastResult(
                provider: provider, windowKind: window, basis: basis,
                currentUsedPercent: 0, currentRemainingPercent: 100,
                resetAt: nil, timeUntilReset: nil,
                burnRatePercentPerHour: nil,
                projectedUsedAtReset: nil, projectedRemainingAtReset: nil,
                estimatedTimeToLimit: nil, limitBeforeReset: false,
                confidence: .low, status: .noData,
                humanSummary: "Not enough activity to forecast yet."
            )
        }

        let used = latest.usedPercent
        let remaining = latest.remainingPercent
        let timeUntilReset = latest.resetAt.map { $0.timeIntervalSince(now) }

        if let deadline = latest.resetAt, deadline <= now {
            return ForecastResult(
                provider: provider, windowKind: window, basis: basis,
                currentUsedPercent: used, currentRemainingPercent: remaining,
                resetAt: deadline, timeUntilReset: timeUntilReset,
                burnRatePercentPerHour: nil, projectedUsedAtReset: nil, projectedRemainingAtReset: nil,
                estimatedTimeToLimit: nil, limitBeforeReset: false, confidence: .low,
                status: .noData, humanSummary: "Waiting for the first reading after reset."
            )
        }

        // Limit already reached.
        if used >= 100 || latest.rateLimitReachedType != nil {
            return ForecastResult(
                provider: provider, windowKind: window, basis: basis,
                currentUsedPercent: used, currentRemainingPercent: remaining,
                resetAt: latest.resetAt, timeUntilReset: timeUntilReset,
                burnRatePercentPerHour: nil,
                projectedUsedAtReset: 100, projectedRemainingAtReset: 0,
                estimatedTimeToLimit: 0, limitBeforeReset: true,
                confidence: latest.sourceConfidence, status: .limited,
                humanSummary: "Limit reached. Resets \(TimeFormatting.relativeCountdown(timeUntilReset))."
            )
        }

        // No reset time -> cannot forecast a deadline.
        guard let resetAt = latest.resetAt, let hoursUntilReset = timeUntilReset.map({ $0 / 3600 }) else {
            let inactive = provider == .claude && window == .fiveHour && used == 0
                && latest.source == "claude.oauth" && latest.sourceConfidence == .high
                && now.timeIntervalSince(latest.timestamp) < 20 * 60
            return ForecastResult(
                provider: provider, windowKind: window, basis: basis,
                currentUsedPercent: used, currentRemainingPercent: remaining,
                resetAt: nil, timeUntilReset: nil,
                burnRatePercentPerHour: nil,
                projectedUsedAtReset: nil, projectedRemainingAtReset: nil,
                estimatedTimeToLimit: nil, limitBeforeReset: false,
                confidence: .low, status: .noData,
                humanSummary: inactive ? "No active five-hour window reported." : "Current usage \(NumberFormatting.percent(used)). Reset time unknown.",
                isInactiveWindow: inactive
            )
        }

        // Need a burn rate.
        let burnBasis: ForecastBasis = basis == .smart && [.sevenDay, .weekly, .monthly].contains(window)
            ? .sinceWindowStart : basis
        guard let burn = BurnRateCalculator.burnRate(series: series, basis: burnBasis, now: now) else {
            return ForecastResult(
                provider: provider, windowKind: window, basis: basis,
                currentUsedPercent: used, currentRemainingPercent: remaining,
                resetAt: resetAt, timeUntilReset: timeUntilReset,
                burnRatePercentPerHour: nil,
                projectedUsedAtReset: used, projectedRemainingAtReset: remaining,
                estimatedTimeToLimit: nil, limitBeforeReset: false,
                confidence: .low, status: statusForProjection(used, used: used),
                humanSummary: "Not enough activity to forecast yet. Current \(NumberFormatting.percent(used))."
            )
        }

        let rate = burn.percentPerHour

        // No recent burn.
        if rate <= 0.01 {
            return ForecastResult(
                provider: provider, windowKind: window, basis: basis,
                currentUsedPercent: used, currentRemainingPercent: remaining,
                resetAt: resetAt, timeUntilReset: timeUntilReset,
                burnRatePercentPerHour: 0,
                projectedUsedAtReset: used, projectedRemainingAtReset: remaining,
                estimatedTimeToLimit: nil, limitBeforeReset: false,
                confidence: confidence(sampleCount: burn.sampleCount, hasModelHistory: false),
                status: statusForProjection(used, used: used),
                humanSummary: "No recent burn. Holding at \(NumberFormatting.percent(used)).",
                projectedCurve: [.init(date: now, usedPercent: used), .init(date: resetAt, usedPercent: used)]
            )
        }

        // Burn bases project the recent rate over the remaining wall-clock time.
        // (Sleep/working-hours weighting lives in the Smart basis, which derives
        // it from your actual hourly usage — no manual bedtime needed.)
        let projected = used + rate * hoursUntilReset

        let timeToLimit = (100 - used) / rate * 3600
        let limitBeforeReset = timeToLimit < (timeUntilReset ?? .infinity)

        let conf = confidence(sampleCount: burn.sampleCount, hasModelHistory: false)
        let status = computeStatus(
            projectedUsed: projected,
            timeToLimit: timeToLimit,
            timeUntilReset: timeUntilReset,
            currentUsed: used
        )

        let summary = makeSummary(
            window: window, used: used, projected: projected,
            basis: burn.effectiveBasis, timeToLimit: timeToLimit,
            limitBeforeReset: limitBeforeReset, timeUntilReset: timeUntilReset
        )

        return ForecastResult(
            provider: provider, windowKind: window, basis: basis,
            currentUsedPercent: used, currentRemainingPercent: remaining,
            resetAt: resetAt, timeUntilReset: timeUntilReset,
            burnRatePercentPerHour: rate,
            projectedUsedAtReset: projected,
            projectedRemainingAtReset: max(0, 100 - projected),
            estimatedTimeToLimit: limitBeforeReset ? timeToLimit : nil,
            limitBeforeReset: limitBeforeReset,
            runOutAt: limitBeforeReset ? now.addingTimeInterval(timeToLimit) : nil,
            confidence: conf, status: status,
            humanSummary: summary,
            sampleCount: burn.sampleCount,
            projectedCurve: [.init(date: now, usedPercent: used), .init(date: resetAt, usedPercent: projected)]
        )
    }

    /// Compose the dashboard result from evidence available at the time of the forecast.
    /// Live callers can supply the token-history fallback and the user's effort scale
    /// via their calibration closure. Replay has only the archived quota observations.
    static func selection(
        provider: Provider, window: WindowKind, snapshots: [UsageSnapshot],
        basis: ForecastBasis, now: Date,
        allowCalibration: Bool = true, reliableConfidence: @autoclosure () -> Bool = true,
        projection: (UsageSnapshot, [UsageSnapshot], Date) -> CalibratedProjection? = { anchor, series, time in
            RecentQuotaForecast.project(current: anchor, snapshots: series, now: time)
                .map { CalibratedProjection($0, activeDays: 0) }
        }
    ) -> (forecast: ForecastResult, calibration: CalibratedProjection?, anchor: UsageSnapshot?) {
        let series: [UsageSnapshot]
        if snapshots.allSatisfy({ $0.provider == provider && $0.windowKind == window && $0.timestamp <= now }) {
            series = snapshots
        } else {
            series = snapshots.filter { $0.provider == provider && $0.windowKind == window && $0.timestamp <= now }
        }
        var result = forecast(provider: provider, window: window, snapshots: series, basis: basis, now: now)
        guard [.sevenDay, .weekly, .monthly].contains(window),
              result.status != .limited, result.status != .noData,
              let latest = series.max(by: { $0.timestamp < $1.timestamp }) else { return (result, nil, nil) }
        let anchor = series.filter {
            RecentQuotaForecast.sameQuota($0, as: latest) && $0.sourceConfidence != .low
                && ($0.windowStart.map { $0 <= now } ?? false) && ($0.resetAt.map { now < $0 } ?? false)
        }.max(by: { $0.timestamp < $1.timestamp }) ?? latest
        let calibration = allowCalibration ? projection(anchor, series, now) : nil
        if basis == .smart, let cp = calibration {
            let projectedNow = cp.quotaEvidenceStart != nil
                ? (cp.projectedCurve.first?.usedPercent ?? anchor.usedPercent)
                : anchor.usedPercent
            result.currentUsedPercent = projectedNow
            result.currentRemainingPercent = max(0, 100 - projectedNow)
            result.resetAt = anchor.resetAt
            result.timeUntilReset = anchor.resetAt?.timeIntervalSince(now)
            result.projectedUsedAtReset = cp.projectedUsedAtReset
            result.projectedRemainingAtReset = max(0, 100 - cp.projectedUsedAtReset)
            result.burnRatePercentPerHour = result.timeUntilReset.flatMap { duration in
                duration > 0 ? (cp.projectedUsedAtReset - projectedNow) / (duration / 3600) : nil
            }
            result.projectedCurve = cp.projectedCurve   // daily-rhythm forecast line
            result.hasUsualPatternHistory = true
            result.baselineEvidenceStart = cp.quotaEvidenceStart
            result.baselineEvidenceEnd = cp.quotaEvidenceEnd
            result.runOutAt = ForecastEngine.runOut(on: cp.projectedCurve)
            result.limitBeforeReset = result.runOutAt != nil
            result.estimatedTimeToLimit = result.runOutAt?.timeIntervalSince(now)
            result.humanSummary = cp.quotaEvidenceStart != nil
                ? "From your recent quota usage: ~\(NumberFormatting.percent(cp.projectedUsedAtReset)) used at reset (est.)."
                : "From your usage history: ~\(NumberFormatting.percent(cp.projectedUsedAtReset)) used at reset (est.)."
            // Full quota cycles provide model-neutral evidence;
            // otherwise retain confidence from the token history.
            result.confidence = cp.quotaHistoryDays >= 7 ? .high
                : (cp.quotaEvidenceStart != nil ? .medium
                    : (cp.activeDays >= 5 ? .high
                        : (cp.activeDays >= 3 ? .medium : result.confidence)))
            // A genuinely pooled team seat (no per-user tier)
            // can't be forecast reliably, so cap its confidence.
            // Team seats WITH a per-user tier expose real
            // individual usage and keep full confidence.
            if provider == .claude, result.confidence == .high, !reliableConfidence() { result.confidence = .medium }
        }
        result.status = weeklyStatus(projectedUsed: result.projectedUsedAtReset ?? result.currentUsedPercent,
                                     currentUsed: result.currentUsedPercent)
        return (conservative(result, snapshots: series, now: now), calibration, anchor)
    }

    /// Smart long windows compare the usual pattern with a sustained recent day.
    /// Keep one selected result so charts, status and advice cannot disagree.
    static func conservative(_ usual: ForecastResult, snapshots: [UsageSnapshot], now: Date) -> ForecastResult {
        guard usual.basis == .smart,
              [.sevenDay, .weekly, .monthly].contains(usual.windowKind),
              usual.status != .limited, usual.status != .noData,
              let usualEnd = usual.projectedUsedAtReset, usualEnd.isFinite,
              let reset = usual.resetAt, reset > now else { return usual }
        let rawMatching = snapshots.filter {
            $0.provider == usual.provider && $0.windowKind == usual.windowKind
                && $0.sourceConfidence != .low && $0.timestamp <= now
                && $0.resetAt.map { abs($0.timeIntervalSince(reset)) <= BurnRateCalculator.resetTimeChangeThreshold } == true
        }
        var matchingSorted = true
        if rawMatching.count > 1 {
            for i in 1..<rawMatching.count where rawMatching[i].timestamp < rawMatching[i - 1].timestamp {
                matchingSorted = false
                break
            }
        }
        let matching = matchingSorted ? rawMatching : rawMatching.sorted { $0.timestamp < $1.timestamp }
        guard let latest = matching.last,
              now.timeIntervalSince(latest.timestamp) <= 3600 else { return usual }
        let quota = matching.filter { RecentQuotaForecast.sameQuota($0, as: latest) }
        let cycle = BurnRateCalculator.latestSeries(quota)
        guard let start = cycle.first(where: {
            $0.timestamp >= latest.timestamp.addingTimeInterval(-86400)
                && $0.timestamp >= (latest.windowStart ?? .distantPast)
        }), latest.timestamp.timeIntervalSince(start.timestamp) >= 18 * 3600,
              latest.usedPercent.isFinite, start.usedPercent.isFinite,
              latest.usedPercent >= start.usedPercent else { return usual }
        let rate = (latest.usedPercent - start.usedPercent) / (latest.timestamp.timeIntervalSince(start.timestamp) / 3600)
        let recentEnd = usual.currentUsedPercent + rate * reset.timeIntervalSince(now) / 3600
        let recentOut = runOut(anchor: now, used: usual.currentUsedPercent, projected: recentEnd, resetAt: reset)
        var selected = usual
        selected.usualProjectedUsedAtReset = usualEnd
        if let usualOut = usual.runOutAt {
            guard let recentOut, recentOut < usualOut else { return selected }
        } else if recentOut == nil && recentEnd <= usualEnd {
            return selected
        }
        selected.usesRecentDailyPace = true
        selected.burnRatePercentPerHour = rate
        selected.projectedUsedAtReset = recentEnd
        selected.projectedRemainingAtReset = max(0, 100 - recentEnd)
        selected.limitBeforeReset = recentOut != nil
        selected.runOutAt = recentOut
        selected.estimatedTimeToLimit = selected.runOutAt?.timeIntervalSince(now)
        selected.status = weeklyStatus(projectedUsed: recentEnd, currentUsed: usual.currentUsedPercent)
        selected.confidence = .medium
        selected.projectedCurve = [.init(date: now, usedPercent: usual.currentUsedPercent),
                                   .init(date: reset, usedPercent: recentEnd)]
        selected.humanSummary = "If recent daily usage continues: approx \(NumberFormatting.percent(recentEnd)) used at reset (est.)."
        return selected
    }

    /// The wall-clock moment a straight line from (anchor, used) to (resetAt,
    /// projected) crosses 100%. Returns nil unless it genuinely crosses before
    /// reset. This is the SAME interpolation the chart draws, so the run-out
    /// marker and the "Runs out" text are guaranteed to line up.
    static func runOut(anchor: Date, used: Double, projected: Double, resetAt: Date) -> Date? {
        guard projected > 100, used < 100, projected > used else { return nil }
        let frac = (100 - used) / (projected - used)
        return anchor.addingTimeInterval(resetAt.timeIntervalSince(anchor) * frac)
    }

    /// First crossing of the same piecewise-linear trajectory drawn by the chart.
    static func runOut(on curve: [ForecastCurvePoint]) -> Date? {
        guard let reset = curve.last?.date else { return nil }
        for (a, b) in zip(curve, curve.dropFirst()) where a.usedPercent < 100 && b.usedPercent >= 100 {
            let fraction = (100 - a.usedPercent) / (b.usedPercent - a.usedPercent)
            let date = a.date.addingTimeInterval(b.date.timeIntervalSince(a.date) * fraction)
            return date < reset ? date : nil
        }
        return nil
    }

    /// Status from a projected used% for long windows. Only flags "watch" when
    /// genuinely close (under ~5% projected left), since a week has room to spare.
    static func weeklyStatus(projectedUsed: Double, currentUsed: Double) -> ForecastStatus {
        if currentUsed >= 100 { return .limited }
        if projectedUsed > 100 { return .risky }
        if projectedUsed >= 95 { return .watch }
        return .safe
    }

    // MARK: - Status rules

    static func computeStatus(
        projectedUsed: Double,
        timeToLimit: TimeInterval,
        timeUntilReset: TimeInterval?,
        currentUsed: Double
    ) -> ForecastStatus {
        if currentUsed >= 100 { return .limited }
        // Imminent exhaustion matters only when it beats the reset. Otherwise
        // a window resetting in 5m could falsely warn about exhaustion in 45m.
        if timeToLimit < 60 * 60, timeToLimit < (timeUntilReset ?? .infinity) { return .limitLikely }
        // risky: projected reaches 100% before reset.
        if projectedUsed > 100 { return .risky }
        // watch: projected 80..<100.
        if projectedUsed >= 80 { return .watch }
        return .safe
    }

    private static func statusForProjection(_ projected: Double, used: Double) -> ForecastStatus {
        if used >= 100 { return .limited }
        if projected >= 100 { return .risky }
        if projected >= 80 { return .watch }
        return .safe
    }

    // MARK: - Confidence

    static func confidence(sampleCount: Int, hasModelHistory: Bool) -> SourceConfidence {
        if sampleCount < 5 { return .low }
        // A data-rich window (frequent snapshots all session) is high-confidence
        // on its own; explicit per-model history also earns it.
        if hasModelHistory || sampleCount >= 24 { return .high }
        return .medium
    }

    // MARK: - Summary

    private static func makeSummary(
        window: WindowKind, used: Double, projected: Double,
        basis: ForecastBasis, timeToLimit: TimeInterval,
        limitBeforeReset: Bool, timeUntilReset: TimeInterval?
    ) -> String {
        let pace = "At \(basis.shortLabel) pace: ~\(NumberFormatting.percent(projected)) at reset (est.)"
        if limitBeforeReset {
            return pace + " · limit in ~\(TimeFormatting.countdown(timeToLimit))"
        }
        return pace + " · limit not before reset"
    }
}
