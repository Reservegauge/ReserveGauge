import Foundation

/// One point on a projected-usage trajectory, for drawing a forecast line that
/// follows the user's daily rhythm instead of a straight constant slope.
struct ForecastCurvePoint: Hashable {
    var date: Date
    var usedPercent: Double
}

/// The result of forecasting a single provider+window.
struct ForecastResult: Identifiable, Hashable {
    var id: String { "\(provider.rawValue)-\(windowKind.rawValue)" }

    var provider: Provider
    var windowKind: WindowKind
    var basis: ForecastBasis

    var currentUsedPercent: Double
    var currentRemainingPercent: Double

    var resetAt: Date?
    var timeUntilReset: TimeInterval?

    /// nil when burn rate cannot be computed (fewer than 2 snapshots).
    var burnRatePercentPerHour: Double?

    /// Clamped projection (0...100+) for display.
    var projectedUsedAtReset: Double?
    var projectedRemainingAtReset: Double?

    /// Time until the limit is hit at current burn, in seconds. nil if no burn.
    var estimatedTimeToLimit: TimeInterval?
    var limitBeforeReset: Bool

    /// Wall-clock moment the projection line crosses 100% (run-out), computed
    /// geometrically from current → projected over time-to-reset. nil unless the
    /// projection actually exceeds 100% before reset. The chart marker and the
    /// "Runs out" text both read this so they always agree.
    var runOutAt: Date?

    var confidence: SourceConfidence
    var status: ForecastStatus

    /// One-line human-readable summary, always framed as an estimate.
    var humanSummary: String

    /// Snapshot count used in the lookback (drives confidence display).
    var sampleCount: Int = 0

    /// Smart-basis projected trajectory (now → reset), weighted by the user's
    /// hourly work profile so the chart's forecast line bends with the day
    /// (flat overnight, steeper at peak hours) rather than being a straight line.
    var projectedCurve: [ForecastCurvePoint]?

    /// Retained Smart baseline when a sustained recent-day comparison is available.
    var usualProjectedUsedAtReset: Double? = nil
    var usesRecentDailyPace: Bool = false
    var hasUsualPatternHistory: Bool = false
    var baselineEvidenceStart: Date? = nil
    var baselineEvidenceEnd: Date? = nil

    /// A fresh Claude quota explicitly reports zero use and no active reset.
    var isInactiveWindow: Bool = false

    var baselineLabel: String {
        baselineEvidenceStart != nil ? "Recent usage" : (hasUsualPatternHistory ? "Usage history" : "Cycle average")
    }
    var baselineEvidenceLabel: String? {
        guard let start = baselineEvidenceStart, let end = baselineEvidenceEnd else { return nil }
        let span = end.timeIntervalSince(start)
        guard span.isFinite, span > 0 else { return nil }
        let days = max(1, Int(ceil(span / 86400)))
        return "Based on usage across \(days) \(days == 1 ? "day" : "days")"
    }
}

/// A "what if" scenario forecast derived from multipliers.
struct ScenarioResult: Identifiable, Hashable {
    var id: String { title }
    var title: String
    var description: String
    var projectedUsedAtReset: Double?
    var estimatedSavingPercent: Double?
    /// Wall-clock run-out for this scenario (nil unless it exceeds 100% before reset).
    var runOutAt: Date?
    var confidence: SourceConfidence
    var assumptions: [String]
    var evidenceLabel: String = "Default estimate"
    var effortTier: String?

    enum LimitOutcome {
        case withinLimit
        case atLimitAtReset
        case runsOutBeforeReset
        case overLimitByReset
        case unknown
    }

    var limitOutcome: LimitOutcome {
        if runOutAt != nil { return .runsOutBeforeReset }
        guard let projected = projectedUsedAtReset, projected.isFinite else { return .unknown }
        if projected > 100 { return .overLimitByReset }
        if projected == 100 { return .atLimitAtReset }
        return .withinLimit
    }

    enum Comparison: Equatable {
        case runOutBeforeReset(scenarioEarly: TimeInterval, currentEarly: TimeInterval)
        case runOutShift(TimeInterval)
        case quotaChange(Double)
        case staysWithinLimit
        case hitsLimit
    }

    func comparison(to forecast: ForecastResult) -> Comparison? {
        if let original = forecast.runOutAt, let scenario = runOutAt {
            if let reset = forecast.resetAt, scenario < reset, original < reset {
                return .runOutBeforeReset(scenarioEarly: reset.timeIntervalSince(scenario),
                                          currentEarly: reset.timeIntervalSince(original))
            }
            let shift = scenario.timeIntervalSince(original)
            return abs(shift) >= 60 ? .runOutShift(shift) : nil
        }
        guard let original = forecast.projectedUsedAtReset, let scenario = projectedUsedAtReset else { return nil }
        if forecast.runOutAt != nil, scenario < 100 { return .staysWithinLimit }
        if runOutAt != nil, original < 100 { return .hitsLimit }
        guard forecast.runOutAt == nil, runOutAt == nil, original <= 100, scenario <= 100 else { return nil }
        let change = original - scenario
        return abs(change) >= 0.5 ? .quotaChange(change) : nil
    }
}

/// Pace analysis for long windows (weekly / 7-day).
struct PaceResult: Hashable {
    enum Verdict: String {
        case underPace = "Under pace"
        case onPace = "On pace"
        case overPace = "Over pace"
        case noData = "No data"
    }

    var verdict: Verdict
    var elapsedRatio: Double          // 0...1
    var idealUsageNow: Double         // %
    var paceDelta: Double             // currentUsed - idealNow (pp)
    var projectedEnd: Double?         // projected used at reset (%)
    var remainingDailyAllowance: Double?  // % per day available
    var daysRemaining: Double
    var summary: String
}

/// A recommendation surfaced to the user.
struct Recommendation: Identifiable, Hashable {
    // Unchanged advice must compare equal across refreshes and retain its row.
    // Include all displayed content so different providers/messages cannot collide.
    var id: String { "\(provider?.rawValue ?? "all"):\(status.rawValue):\(message)" }
    var provider: Provider?
    var status: ForecastStatus
    var message: String
    /// A standardised next step for recommendations that can share one row.
    var dashboardAction: String?
}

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
