import Foundation

/// Produces "what if" scenarios by scaling the projected *additional* usage for
/// a window with effort/model/speed multipliers. Works for any window: the 5h
/// burn-based projection or the calibrated weekly projection.
enum ScenarioEngine {

    static func scenarios(
        forecast: ForecastResult, snapshot: UsageSnapshot, history: [UsageSnapshot] = [], now: Date = Date()
    ) -> [ScenarioResult] {
        let provider = forecast.provider, currentUsed = forecast.currentUsedPercent

        guard provider == .codex || provider == .claude,
              forecast.status != .limited && forecast.status != .noData,
              let curve = forecast.projectedCurve, let end = curve.last else { return [] }
        let futureAdditional = end.usedPercent - currentUsed
        guard futureAdditional > 0.1 else { return [] }

        let currentEffort = snapshot.effortLevel?.lowercased()
        let currentMult = ScenarioMultipliers.effortMultiplier(provider: provider, effort: currentEffort) ?? 1.0
        let effortAssumed = (currentEffort == nil)

        // Only future usage scales with a changed setting; what's already spent doesn't.
        func project(ratio: Double) -> Double {
            currentUsed + futureAdditional * ratio
        }
        func runOut(_ ratio: Double) -> Date? {
            ForecastEngine.runOut(on: curve.map {
                ForecastCurvePoint(date: $0.date, usedPercent: currentUsed + ($0.usedPercent - currentUsed) * ratio)
            })
        }
        func saving(ratio: Double) -> Double { futureAdditional * (1 - ratio) }
        var results: [ScenarioResult] = []

        let effortTable = provider == .claude
            ? ScenarioMultipliers.claudeEffort
            : ScenarioMultipliers.codexEffort
        // 'low' is treated as the practical floor (minimal is rarely used).
        let order = provider == .claude
            ? ["low", "medium", "high", "xhigh", "max"]
            : ["low", "medium", "high", "xhigh"]

        func effortScenario(tier: String, direction: String) -> ScenarioResult? {
            guard let m = effortTable[tier] else { return nil }
            let comparison = observedComparison(target: tier, snapshot: snapshot, history: history, now: now)
            let observed = comparison.ratio
            let ratio = observed ?? m / currentMult
            let p = project(ratio: ratio)
            var label = observed != nil ? "Observed pace · estimate" : "Default · \(String(format: "%.2f", ratio))× burn"
            if observed == nil {
                if effortAssumed { label += "\nAssumes high effort" }
                if snapshot.metadataSource?.hasSuffix(".mixed") == true { label += "\nMixed session settings" }
            }
            return ScenarioResult(
                title: "\(direction): \(tier)",
                description: "\(direction) to \(tier) effort: ~\(NumberFormatting.percent(p)) used at reset",
                projectedUsedAtReset: p,
                estimatedSavingPercent: saving(ratio: ratio),
                runOutAt: runOut(ratio),
                confidence: .low,
                assumptions: observed != nil
                    ? ["Uses recent observed quota burn per hour for both effort levels, with the same account, model, speed and quota.",
                       "Assumes comparable work and that the baseline represents the current effort. Workload differences can affect the result."]
                    : [comparison.reason, "Default effort ratio: \(String(format: "%.2f", ratio))× future usage. Not measured from your history."] + assumptions(effortAssumed: effortAssumed),
                evidenceLabel: label,
                effortTier: tier
            )
        }

        let curIdx = order.firstIndex(of: currentEffort ?? "high")
        if let ci = curIdx, ci > 0, let s = effortScenario(tier: order[ci - 1], direction: "Lower") {
            results.append(s)
        }
        if let ci = curIdx, ci < order.count - 1, let s = effortScenario(tier: order[ci + 1], direction: "Higher") {
            results.append(s)
        }

        // Fast Mode (Codex) — shown before the worst-case tier so it stays visible.
        if provider == .codex {
            let reportedSpeed = ScenarioMultipliers.speedMultiplier(snapshot.speedMode)
            let currentSpeedMult = reportedSpeed ?? 1.0
            let speedAssumptions = reportedSpeed == nil ? ["Current speed is unknown; assumes standard speed."] : []
            let speedLabel = "Default speed estimate" + (reportedSpeed == nil ? "\nAssumes standard speed" : "")
            if currentSpeedMult > 1.0 {
                let ratio = 1.0 / currentSpeedMult
                let p = project(ratio: ratio)
                results.append(ScenarioResult(
                    title: "Fast Mode off",
                    description: "Turning Fast Mode off: ~\(NumberFormatting.percent(p)) used at reset",
                    projectedUsedAtReset: p,
                    estimatedSavingPercent: saving(ratio: ratio),
                    runOutAt: runOut(ratio),
                    confidence: .low,
                    assumptions: ["Assumes Fast Mode ~\(String(format: "%.1f", currentSpeedMult))× the standard burn. Not measured from your history."] + speedAssumptions,
                    evidenceLabel: speedLabel
                ))
            } else {
                let fastMult = ScenarioMultipliers.codexSpeed["fast-gpt-5.5"] ?? 2.5
                let p = project(ratio: fastMult)
                results.append(ScenarioResult(
                    title: "Fast Mode on",
                    description: "Switching to Fast Mode: ~\(NumberFormatting.percent(p)) used at reset",
                    projectedUsedAtReset: p,
                    estimatedSavingPercent: saving(ratio: fastMult),
                    runOutAt: runOut(fastMult),
                    confidence: .low,
                    assumptions: ["Assumes Fast Mode ~\(String(format: "%.1f", fastMult))× the standard burn. Not measured from your history."] + speedAssumptions,
                    evidenceLabel: speedLabel
                ))
            }
        }

        // Heaviest tier last (worst case), only if not already adjacent.
        if let ci = curIdx, let top = order.last, ci < order.count - 2,
           let s = effortScenario(tier: top, direction: "Max") {
            results.append(s)
        }

        return results
    }

    /// Observed pace is not a causal effort cost: compare only like-for-like
    /// contexts and retain low confidence because workloads can still differ.
    static func observedComparison(target: String, snapshot: UsageSnapshot,
                                   history: [UsageSnapshot], now: Date) -> (ratio: Double?, reason: String) {
        guard let account = snapshot.accountKey, !account.isEmpty else {
            return (nil, "No verified account scope for this reading.")
        }
        guard let model = snapshot.modelId, !model.isEmpty else { return (nil, "Current model is unknown.") }
        guard let current = snapshot.effortLevel?.lowercased() else { return (nil, "Current effort is unknown.") }
        guard snapshot.provider == .claude || snapshot.speedMode?.isEmpty == false else {
            return (nil, "Current speed mode is unknown.")
        }
        if snapshot.metadataSource?.hasSuffix(".mixed") == true {
            return (nil, "Recent sessions do not share one verified model, effort and speed context.")
        }
        if snapshot.metadataSource == "codex.turn-context.configured-speed" {
            return (nil, "Speed comes from configuration, not these turns. Per-session overrides are not verified.")
        }
        guard validMetadata(snapshot, at: now) else {
            return (nil, "No fresh observed session settings. Configuration defaults do not count as observations.")
        }
        guard ["codex.app-server", "claude.statusline", "claude.oauth"].contains(snapshot.source),
              snapshot.timestamp <= now, now.timeIntervalSince(snapshot.timestamp) <= 3600,
              snapshot.sourceConfidence != .low else { return (nil, "The quota reading is stale or not an eligible live source.") }
        let start = now.addingTimeInterval(-14 * 86400)
        // Keep other efforts in the sequence: filtering them out first would
        // attribute intervening mixed-effort usage to a single effort.
        let readings = history.filter {
            $0.provider == snapshot.provider && $0.windowKind == snapshot.windowKind
                && $0.accountKey == account && $0.timestamp >= start && $0.timestamp <= now
        }.sorted { $0.timestamp < $1.timestamp }
        var deltas: [String: Double] = [:], durations: [String: Double] = [:]
        var counts: [String: Int] = [:], days: [String: Set<Int>] = [:]
        for (a, b) in zip(readings, readings.dropFirst()) {
            let seconds = b.timestamp.timeIntervalSince(a.timestamp)
            guard seconds >= 60, seconds <= 900,
                  a.source == snapshot.source, b.source == snapshot.source,
                  validMetadata(a, at: a.timestamp), validMetadata(b, at: b.timestamp),
                  a.metadataSource == snapshot.metadataSource, b.metadataSource == snapshot.metadataSource,
                  a.sourceConfidence != .low, b.sourceConfidence != .low,
                  a.modelId == model, b.modelId == model,
                  a.speedMode == snapshot.speedMode, b.speedMode == snapshot.speedMode,
                  a.limitId == snapshot.limitId, b.limitId == snapshot.limitId,
                  a.planType == snapshot.planType, b.planType == snapshot.planType,
                  a.windowDurationMins == snapshot.windowDurationMins,
                  b.windowDurationMins == snapshot.windowDurationMins,
                  let reset = a.resetAt, reset == b.resetAt, b.timestamp < reset,
                  let effort = a.effortLevel?.lowercased(), effort == b.effortLevel?.lowercased(),
                  a.usedPercent.isFinite, b.usedPercent.isFinite,
                  a.usedPercent >= 0, b.usedPercent < 100,
                  b.usedPercent - a.usedPercent >= 1 else { continue }
            deltas[effort, default: 0] += b.usedPercent - a.usedPercent
            durations[effort, default: 0] += seconds
            counts[effort, default: 0] += 1
            days[effort, default: []].insert(Int(b.timestamp.timeIntervalSince1970 / 86400))
        }
        func rate(_ effort: String) -> Double? {
            guard counts[effort, default: 0] >= 3,
                  days[effort, default: []].count >= 2,
                  let duration = durations[effort], duration >= 1800,
                  let delta = deltas[effort], delta > 0 else { return nil }
            return delta / duration
        }
        guard let from = rate(current), let to = rate(target.lowercased()) else {
            return (nil, "Need 3 comparable intervals, 30 minutes of coverage and 2 days for both effort levels in the last 14 days.")
        }
        let ratio = to / from
        return (ratio.isFinite && ratio > 0 ? ratio : nil, "Recent comparable effort paces are available.")
    }

    private static func validMetadata(_ reading: UsageSnapshot, at date: Date) -> Bool {
        guard let source = reading.metadataSource,
              (reading.provider == .codex ? ["codex.turn-context"] : ["claude.transcript", "claude.statusline"]).contains(source),
              let at = reading.metadataAt, at <= date, date.timeIntervalSince(at) <= 3600 else { return false }
        return true
    }

    private static func assumptions(effortAssumed: Bool) -> [String] {
        var a = ["Assumes comparable work and that the baseline represents the current effort."]
        if effortAssumed { a.append("Current effort unknown; assumed high.") }
        return a
    }
}
