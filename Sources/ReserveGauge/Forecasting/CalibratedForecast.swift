import Foundation

/// Long-window projection. With enough recent observed quota coverage it uses
/// model-neutral quota percentages; otherwise it falls back to local token history.
struct CalibratedProjection: Hashable {
    var projectedUsedAtReset: Double   // raw quota demand
    var activeDays: Int                 // days with real usage in the last week (calibration depth)
    var usageAheadOfUsual: Bool         // current quota use ahead of the usual profile
    var projectedCurve: [ForecastCurvePoint]   // now → reset, weighted by daily rhythm
    var quotaEvidenceStart: Date? = nil
    var quotaEvidenceEnd: Date? = nil
    var quotaHistoryDays: Double = 0
}

enum CalibratedForecast {
    /// When true, project() prints every intermediate term to stdout. CLI-only diagnostic.
    static var debug = false

    static func project(
        provider: Provider,
        longSnapshot: UsageSnapshot,
        history: UsageHistory,
        quotaSnapshots: [UsageSnapshot],
        effortScale: Double = 1.0,
        calibrationFactor: Double = 1.0,
        now: Date = Date()
    ) -> CalibratedProjection? {
        guard let resetAt = longSnapshot.resetAt,
              let mins = longSnapshot.windowDurationMins, mins > 0 else { return nil }

        let quotaPattern = RecentQuotaForecast.project(current: longSnapshot,
                                                       snapshots: quotaSnapshots,
                                                       now: now)

        let windowStart = resetAt.addingTimeInterval(-mins * 60)
        let tokensThisWindow = history.tokens(provider, since: windowStart)
        let used = longSnapshot.usedPercent
        let baselineDaily = history.averageDailyTokens(provider, lastDays: 7, now: now)
        let activeDays = history.recentSeries(provider, days: 7, now: now).filter { $0.tokens > 0 }.count

        if let quotaPattern {
            // The recent quota pattern already contains the user's real mix of models
            // and effort settings. Scaling it by a token-derived factor would
            // reintroduce the model sensitivity this forecast avoids.
            return CalibratedProjection(
                projectedUsedAtReset: quotaPattern.projectedUsedAtReset,
                activeDays: activeDays,
                usageAheadOfUsual: quotaPattern.usageAheadOfUsual,
                projectedCurve: quotaPattern.projectedCurve,
                quotaEvidenceStart: quotaPattern.evidenceStart,
                quotaEvidenceEnd: quotaPattern.evidenceEnd,
                quotaHistoryDays: quotaPattern.observedDays
            )
        }
        guard tokensThisWindow > 0, used > 0, baselineDaily > 0 else { return nil }

        let recentDaily = history.recencyWeightedDailyTokens(provider, lastDays: 7, now: now)

        // Personal quota-% per token, learned from this window so far.
        let pctPerToken = used / Double(tokensThisWindow)

        // Keep the token-based estimate as a fallback until enough complete
        // quota cycles exist for a model-neutral weekly profile.
        let projDaily = max(recentDaily, baselineDaily)   // never under-forecast a spike

        let daysRemaining = max(0, resetAt.timeIntervalSince(now)) / 86_400
        // Time-of-day + day-of-week aware: weight remaining time by when the user
        // actually works. ONE walk yields both the total and the chart curve, so
        // an overnight stretch counts for less than peak hours, and a quiet
        // weekend into busy weekdays projects heavier.
        let walk = history.effectiveDaysCurve(provider, from: now, to: resetAt, weekdayWeighted: true, samples: 40)
        let effectiveDays = walk.last?.days ?? 0

        // Forward burn rate, in quota-% per effective day. Two anchors:
        //   • historical: 7-day token average × this window's %/token.
        //   • realised:   the pace actually set THIS window (used ÷ elapsed
        //     effective days). This reacts immediately to a hot week and is
        //     immune to the partial-current-day deflation that drags the
        //     historical average down.
        // Once we've watched enough of the window to trust it, never project
        // below the realised pace — the forecast must not say you'll finish the
        // week slower than you're actually going.
        let baseRatePerEffDay = projDaily * pctPerToken
        let elapsedEff = max(0.0001, history.effectiveDaysCurve(provider, from: windowStart, to: now, weekdayWeighted: true, samples: 1).last?.days ?? (now.timeIntervalSince(windowStart) / 86_400))
        let realisedRatePerEffDay = used / elapsedEff
        let trustRealised = elapsedEff >= 0.75    // enough of the window elapsed to be reliable
        let ratePerEffDay = trustRealised ? max(realisedRatePerEffDay, baseRatePerEffDay) : baseRatePerEffDay

        // Scale only FUTURE burn by the current-vs-recent effort ratio.
        let projectedAdditional = ratePerEffDay * effectiveDays * effortScale * calibrationFactor
        let projected = used + projectedAdditional

        if debug {
            let f = { (d: Double) in String(format: "%.3f", d) }
            print("  windowStart=\(ISO8601DateFormatter().string(from: windowStart))  windowMins=\(Int(mins))")
            print("  used=\(f(used))%  tokensThisWindow=\(tokensThisWindow)")
            print("  pctPerToken=\(String(format: "%.6f", pctPerToken))  (=> 1% costs ~\(Int(1/pctPerToken)) tokens)")
            print("  baselineDaily(7d avg)=\(Int(baselineDaily))  recentDaily(weighted)=\(Int(recentDaily))  => fallbackDaily=\(Int(projDaily))")
            print("  rawDaysRemaining=\(f(daysRemaining))  effectiveDays(hour+weekday weighted)=\(f(effectiveDays))  shrink=\(f(daysRemaining > 0 ? effectiveDays/daysRemaining : 0))x")
            print("  elapsedEff=\(f(elapsedEff))d  baseRate=\(f(baseRatePerEffDay))%/eff-day  realisedRate=\(f(realisedRatePerEffDay))%/eff-day  trust=\(trustRealised)  => rate=\(f(ratePerEffDay))%/eff-day")
            print("  projectedAdditional = rate*effectiveDays*effort*calib = \(f(projectedAdditional))%")
            print("  => projected used at reset = \(f(used))% + \(f(projectedAdditional))% = \(f(projected))%  (\(f(100-projected))% left)")
        }

        // Chart trajectory derived from the same single walk (no per-point re-walk):
        // flat overnight, steeper at peak hours, instead of a straight slope.
        let projectedCurve = walk.map { point in
            ForecastCurvePoint(date: point.date,
                               usedPercent: used + ratePerEffDay * point.days * effortScale * calibrationFactor)
        }

        return CalibratedProjection(
            projectedUsedAtReset: projected,
            activeDays: activeDays,
            usageAheadOfUsual: false,
            projectedCurve: projectedCurve
        )
    }
}
