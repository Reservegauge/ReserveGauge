import Foundation

func scenarioRegressionChecks(_ check: (String, Bool) -> Void) {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let reset = now.addingTimeInterval(86400)
    let snapshot = UsageSnapshot(provider: .codex, timestamp: now, windowKind: .sevenDay,
        usedPercent: 40, resetAt: reset, accountKey: "qa-account", limitId: "codex",
        modelId: "qa-model", effortLevel: "high", speedMode: "standard", source: "codex.app-server", metadataSource: "codex.turn-context", metadataAt: now)
    // Both levels have four disjoint 10-minute intervals over two UTC days.
    // High burns 4 points/interval, medium 2: observed ratio must be 0.5,
    // independently of the default table's 0.8.
    var history: [UsageSnapshot] = []
    for day in [1.0, 2.0] {
        for (offset, effort, delta) in [(0.0, "high", 4.0), (3600.0, "medium", 2.0)] {
            for i in 0...2 {
                var s = snapshot
                s.timestamp = now.addingTimeInterval(-day * 86400 + offset + Double(i) * 600)
                s.metadataAt = s.timestamp
                s.effortLevel = effort
                s.usedPercent = 10 + Double(i) * delta
                history.append(s)
            }
        }
    }
    func ratio(_ rows: [UsageSnapshot], _ current: UsageSnapshot = snapshot) -> Double? {
        ScenarioEngine.observedComparison(target: "medium", snapshot: current, history: rows, now: now).ratio
    }
    check("scenario learns observed ratio rather than default", ratio(history) == 0.5)
    check("scenario order independent", ratio(history.reversed()) == 0.5)
    check("scenario sparse evidence falls back", ratio(Array(history.prefix(3))) == nil)
    for field in ["account", "model", "speed", "quota", "source", "confidence", "stale", "future", "reset", "nonfinite", "effort"] {
        let changed = history.map { value -> UsageSnapshot in
            var s = value
            switch field {
            case "account": s.accountKey = "other-account"
            case "model": s.modelId = "other-model"
            case "speed": s.speedMode = "fast-gpt-5.5"
            case "quota": s.limitId = "other-quota"
            case "source": s.source = "estimated"
            case "confidence": s.sourceConfidence = .low
            case "stale": s.timestamp = s.timestamp.addingTimeInterval(-15 * 86400)
            case "future": s.timestamp = s.timestamp.addingTimeInterval(4 * 86400)
            case "reset": s.resetAt = s.timestamp
            case "nonfinite": s.usedPercent = .nan
            default: s.effortLevel = nil
            }
            return s
        }
        check("scenario rejects \(field) evidence", ratio(changed) == nil)
    }
    var claude = snapshot; claude.provider = .claude; claude.source = "claude.statusline"; claude.speedMode = nil; claude.metadataSource = "claude.transcript"
    let claudeHistory = history.map { row -> UsageSnapshot in
        var s = row; s.provider = .claude; s.source = "claude.statusline"; s.speedMode = nil; s.metadataSource = "claude.transcript"; return s
    }
    check("Claude learns without a speed mode", ScenarioEngine.observedComparison(target: "medium", snapshot: claude, history: claudeHistory, now: now).ratio == 0.5)
    var interrupted = history
    // An intervening different effort must break each would-be interval.
    for row in history where row.effortLevel == "medium" {
        var other = row; other.timestamp = row.timestamp.addingTimeInterval(-300); other.effortLevel = "high"
        interrupted.append(other)
    }
    check("scenario never bridges mixed effort intervals", ratio(interrupted) == nil)
    let resetEdges = history.enumerated().map { index, row -> UsageSnapshot in
        var s = row; s.resetAt = reset.addingTimeInterval(Double(index) * 10); return s
    }
    check("scenario never bridges resets", ratio(resetEdges) == nil)
    let wideGaps = history.map { row -> UsageSnapshot in
        var s = row; s.timestamp = now.addingTimeInterval(row.timestamp.timeIntervalSince(now) * 2); return s
    }
    check("scenario ignores gaps longer than fifteen minutes", ratio(wideGaps) == nil)
    var configured = snapshot; configured.metadataSource = "codex.config"
    check("configuration hints cannot count as observed settings",
          ScenarioEngine.observedComparison(target: "medium", snapshot: configured, history: history, now: now).reason.contains("Configuration"))
    var mixed = snapshot; mixed.metadataSource = "codex.turn-context.mixed"
    check("mixed sessions cannot be attributed to one effort",
          ScenarioEngine.observedComparison(target: "medium", snapshot: mixed, history: history, now: now).ratio == nil)
    var configuredSpeed = snapshot; configuredSpeed.metadataSource = "codex.turn-context.configured-speed"
    check("configured speed is not misrepresented as observed speed",
          ScenarioEngine.observedComparison(target: "medium", snapshot: configuredSpeed, history: history, now: now).reason.contains("Per-session overrides"))
    let legacy = history.map { row -> UsageSnapshot in
        var s = row; s.metadataSource = nil; s.metadataAt = nil; return s
    }
    check("old metadata gaps are not filled from current settings", ratio(legacy) == nil)
    let futureMetadata = history.map { row -> UsageSnapshot in
        var s = row; s.metadataAt = s.timestamp.addingTimeInterval(1); return s
    }
    check("settings from after a reading cannot train historical rates", ratio(futureMetadata) == nil)
    var noSpeed = snapshot; noSpeed.speedMode = nil
    check("unknown speed fallback explains the missing field",
          ScenarioEngine.observedComparison(target: "medium", snapshot: noSpeed, history: history, now: now).reason.contains("speed mode is unknown"))
    var unknown = snapshot; unknown.effortLevel = nil
    check("scenario unknown effort does not learn", ratio(history, unknown) == nil)
    var f = ForecastEngine.forecast(provider: .codex, window: .sevenDay, snapshots: [], basis: .smart, now: now)
    f.currentUsedPercent = 40; f.status = .safe; f.confidence = .high
    f.projectedUsedAtReset = 120
    f.projectedCurve = [.init(date: now, usedPercent: 40), .init(date: reset, usedPercent: 120)]
    let observed = ScenarioEngine.scenarios(forecast: f, snapshot: snapshot, history: history, now: now)
    let lower = observed.first { $0.title == "Lower: medium" }
    check("scenario preserves spent quota and scales future only", lower?.projectedUsedAtReset == 80)
    check("scenario observed evidence visible and confidence honest", lower?.evidenceLabel == "Observed pace · estimate" && lower?.confidence == .low)
    check("scenario lower pace removes pre-reset run-out", lower?.runOutAt == nil)
    let defaults = ScenarioEngine.scenarios(forecast: f, snapshot: snapshot, now: now)
    let fallback = defaults.first { $0.title == "Lower: medium" }
    check("scenario default ratio preserves established behaviour", fallback?.projectedUsedAtReset == 104)
    check("scenario fallback identifies unmeasured ratio", fallback?.assumptions.joined().contains("Not measured") == true)
    check("scenario fallback recalculates run-out", fallback?.runOutAt != nil)
    check("scenario speed remains explicitly default", defaults.first { $0.title == "Fast Mode on" }?.evidenceLabel == "Default speed estimate")
    f.status = .limited
    check("scenario known limit suppresses guesses", ScenarioEngine.scenarios(forecast: f, snapshot: snapshot, history: history, now: now).isEmpty)
}
