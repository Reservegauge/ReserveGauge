import Foundation

/// Computes burn rate (% per hour) from a snapshot series, with reset detection.
enum BurnRateCalculator {

    /// A substantial drop in used% implies the provider reset the window.
    static let resetDropThreshold: Double = 12   // percentage points
    /// A reset-time change larger than this (seconds) implies a new window.
    static let resetTimeChangeThreshold: TimeInterval = 10 * 60

    struct BurnRate {
        var percentPerHour: Double
        var sampleCount: Int
        var hoursElapsed: Double
        var effectiveBasis: ForecastBasis
    }

    /// Return the most recent contiguous series, splitting on detected resets.
    /// Input must be sorted ascending by timestamp.
    static func latestSeries(_ snapshots: [UsageSnapshot]) -> [UsageSnapshot] {
        guard !snapshots.isEmpty else { return [] }
        var startIndex = 0
        for i in 1..<snapshots.count {
            let prev = snapshots[i - 1]
            let cur = snapshots[i]

            // Used percent dropped substantially -> window reset / correction.
            if cur.usedPercent < prev.usedPercent - resetDropThreshold {
                startIndex = i
                continue
            }
            // Reset time shifted substantially -> new window series.
            if let a = prev.resetAt, let b = cur.resetAt,
               abs(b.timeIntervalSince(a)) > resetTimeChangeThreshold {
                startIndex = i
                continue
            }
        }
        return Array(snapshots[startIndex...])
    }

    /// Compute burn rate for the given basis over a (sorted) series.
    /// Returns nil when fewer than 2 usable samples exist.
    static func burnRate(series: [UsageSnapshot], basis: ForecastBasis, now: Date) -> BurnRate? {
        guard let latest = series.last, series.count >= 2 else { return nil }

        if basis == .smart {
            // Try progressively longer windows; first viable one wins.
            for candidate: ForecastBasis in [.last1h, .last3h, .last6h, .sinceWindowStart] {
                if let r = burnRate(series: series, basis: candidate, now: now) {
                    return BurnRate(percentPerHour: r.percentPerHour,
                                    sampleCount: r.sampleCount,
                                    hoursElapsed: r.hoursElapsed,
                                    effectiveBasis: candidate)
                }
            }
            return nil
        }

        if basis == .sinceWindowStart {
            guard let start = latest.windowStart else { return nil }
            let hours = latest.timestamp.timeIntervalSince(start) / 3600
            guard hours > 0.01 else { return nil }
            return BurnRate(percentPerHour: latest.usedPercent / hours,
                            sampleCount: series.count,
                            hoursElapsed: hours,
                            effectiveBasis: basis)
        }

        guard let lookback = basis.lookbackSeconds else { return nil }
        let windowStart = latest.timestamp.addingTimeInterval(-lookback)
        let inWindow = series.filter { $0.timestamp >= windowStart }
        guard let earliest = inWindow.first, inWindow.count >= 2 else { return nil }

        // A single rounded quota tick over a few minutes exaggerates the hourly pace.
        let span = latest.timestamp.timeIntervalSince(earliest.timestamp)
        guard span >= 15 * 60 else { return nil }
        let hours = span / 3600

        let delta = latest.usedPercent - earliest.usedPercent
        return BurnRate(percentPerHour: delta / hours,
                        sampleCount: inWindow.count,
                        hoursElapsed: hours,
                        effectiveBasis: basis)
    }
}
