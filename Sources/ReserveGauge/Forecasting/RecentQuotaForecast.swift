import Foundation

struct RecentQuotaProjection {
    var projectedUsedAtReset: Double
    var projectedCurve: [ForecastCurvePoint]
    var usageAheadOfUsual: Bool
    var evidenceStart: Date
    var evidenceEnd: Date
    var observedDays: Double
}

/// Uses quota-percentage deltas from the latest 14 days, including partial cycles.
/// Seven-day half-life: an equally covered newer week has twice the older week's weight.
/// Unobserved gaps and reset jumps are never counted as idle time or quota burn.
enum RecentQuotaForecast {
    static func project(current: UsageSnapshot, snapshots: [UsageSnapshot], now: Date = Date()) -> RecentQuotaProjection? {
        guard [.sevenDay, .weekly, .monthly].contains(current.windowKind),
              current.sourceConfidence != .low, current.usedPercent.isFinite,
              current.timestamp <= now, now.timeIntervalSince(current.timestamp) <= 3600,
              let reset = current.resetAt, reset > now,
              let duration = current.windowDurationMins, duration >= 6 * 1440 else { return nil }
        let cutoff = now.addingTimeInterval(-14 * 86400)
        var candidates: [UsageSnapshot] = []
        candidates.reserveCapacity(snapshots.count + 1)
        var sortedByTs = true
        var prevTs = Date.distantPast
        func consider(_ s: UsageSnapshot) {
            guard s.provider == current.provider && s.windowKind == current.windowKind
                && s.sourceConfidence != .low && s.usedPercent.isFinite
                && s.timestamp <= current.timestamp
                && abs((s.windowDurationMins ?? 0) - duration) <= 1
                && sameQuota(s, as: current) else { return }
            if s.timestamp < prevTs { sortedByTs = false }
            prevTs = s.timestamp
            candidates.append(s)
        }
        for s in snapshots { consider(s) }
        consider(current)
        if !sortedByTs { candidates.sort { $0.timestamp < $1.timestamp } }
        // Merge duplicate observations in one sorted pass so transport frequency cannot alter the estimate.
        var readings: [UsageSnapshot] = []
        readings.reserveCapacity(candidates.count)
        for s in candidates {
            if let last = readings.last, last.timestamp == s.timestamp {
                if s.usedPercent > last.usedPercent { readings[readings.count - 1] = s }
            } else {
                readings.append(s)
            }
        }
        let decay = log(2.0) / (7 * 86400)
        var weightedBurn = 0.0, weightedSeconds = 0.0, coveredSeconds = 0.0
        var evidenceStart: Date?, evidenceEnd: Date?
        var highWater = readings.first?.usedPercent ?? 0
        for (a, b) in zip(readings, readings.dropFirst()) {
            let seconds = b.timestamp.timeIntervalSince(a.timestamp)
            // A correction followed by a rebound is not new consumption. Count
            // only progress beyond the highest reading in the same quota cycle.
            guard let ar = a.resetAt, let br = b.resetAt,
                  abs(ar.timeIntervalSince(br)) <= BurnRateCalculator.resetTimeChangeThreshold else {
                highWater = b.usedPercent
                continue
            }
            let previousHigh = highWater
            highWater = max(highWater, b.usedPercent)
            guard seconds > 0, seconds <= 86400,
                  b.timestamp > cutoff,
                  a.timestamp >= ar.addingTimeInterval(-duration * 60 - 3600),
                  b.timestamp <= br else { continue }
            let start = max(cutoff, a.timestamp), end = b.timestamp
            // Integrate the exponential weight over the interval, rather than weighting samples.
            let weightSeconds = (exp(decay * end.timeIntervalSince(now)) - exp(decay * start.timeIntervalSince(now))) / decay
            weightedBurn += (highWater - previousHigh) / seconds * weightSeconds
            weightedSeconds += weightSeconds
            coveredSeconds += end.timeIntervalSince(start)
            evidenceStart = min(evidenceStart ?? start, start)
            evidenceEnd = max(evidenceEnd ?? end, end)
        }
        // Two observed days prevent a short burst from becoming the longer-term baseline.
        guard coveredSeconds >= 2 * 86400, weightedSeconds > 0,
              let first = evidenceStart, let last = evidenceEnd else { return nil }
        let perSecond = weightedBurn / weightedSeconds
        let projected = current.usedPercent + perSecond * reset.timeIntervalSince(now)
        let curve = [ForecastCurvePoint(date: now, usedPercent: current.usedPercent),
                     ForecastCurvePoint(date: reset, usedPercent: projected)]
        let elapsed = current.windowStart.map { max(0, now.timeIntervalSince($0)) } ?? 0
        return RecentQuotaProjection(projectedUsedAtReset: projected, projectedCurve: curve,
            usageAheadOfUsual: current.usedPercent > perSecond * elapsed + 10,
            evidenceStart: first, evidenceEnd: last, observedDays: coveredSeconds / 86400)
    }

    static func sameQuota(_ historical: UsageSnapshot, as current: UsageSnapshot) -> Bool {
        guard historical.accountKey == current.accountKey else { return false }
        if current.provider == .claude && current.windowKind == .sevenDay {
            let aggregateIDs: Set<String?> = [nil, "claude-sevenDay"]
            if aggregateIDs.contains(historical.limitId), aggregateIDs.contains(current.limitId) { return true }
            return historical.limitId == current.limitId
        }
        // Older Codex builds stored the unnamed top-level account bucket with no ID.
        if current.provider == .codex,
           (historical.limitId == "codex" && current.limitId == nil ||
            current.limitId == "codex" && historical.limitId == nil) { return true }
        if historical.limitId != nil || current.limitId != nil { return historical.limitId == current.limitId }
        if historical.limitName != nil || current.limitName != nil { return historical.limitName == current.limitName }
        return true
    }
}

extension CalibratedProjection {
    init(_ quotaPattern: RecentQuotaProjection, activeDays: Int) {
        self.init(
            projectedUsedAtReset: quotaPattern.projectedUsedAtReset,
            activeDays: activeDays,
            usageAheadOfUsual: quotaPattern.usageAheadOfUsual,
            projectedCurve: quotaPattern.projectedCurve,
            quotaEvidenceStart: quotaPattern.evidenceStart,
            quotaEvidenceEnd: quotaPattern.evidenceEnd,
            quotaHistoryDays: quotaPattern.observedDays
        )
    }
}
