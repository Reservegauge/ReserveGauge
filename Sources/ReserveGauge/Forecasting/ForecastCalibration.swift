import Foundation

/// Learns each window's systematic forecast bias from real outcomes. Every time
/// a window resets, it compares what the projection had said the final usage
/// would be against what actually happened, and nudges a per-window correction
/// factor toward closing that gap. The factor is clamped and only applied after
/// a couple of completed windows, so the forecast self-corrects over time
/// without a single odd week swinging it wildly.
///
/// Static + lock-guarded (compute runs off the main actor); persisted so the
/// learning survives relaunches.
enum ForecastCalibration {
    private struct Stat: Codable {
        var factor: Double
        var count: Int
        /// Starts a clean calibration generation. Nil identifies persisted
        /// factors from before accuracy evidence was retained.
        var evidenceStartedAt: Date?
    }
    private struct Track { var resetAt: Date; var predicted: Double; var peakUsed: Double; var started: Date }

    /// One graded window, kept so the app can show how close the forecast was.
    /// The calibrator already computes this to correct itself; retaining it is what
    /// lets the forecast prove its own accuracy instead of just asserting it.
    struct Sample: Codable, Equatable {
        var at: Date
        var predicted: Double      // projected final usage %, as forecast during the window
        var actual: Double         // usage % actually reached before the reset
        var errorPP: Double { actual - predicted }
    }

    private static let lock = NSLock()
    private static var stats: [String: Stat] = loadStats()
    private static var samples: [String: [Sample]] = loadSamples()
    private static var tracking: [String: Track] = [:]
    private static let fileURL = LocalFileStore.baseDirectory.appendingPathComponent("forecast-calibration.json")
    private static let samplesURL = LocalFileStore.baseDirectory.appendingPathComponent("forecast-accuracy.json")
    private static let maxSamples = 8       // a couple of months of weekly windows
    private static let alpha = 0.4          // adaptation speed per reset
    private static let minSamples = 2       // don't apply a factor until proven
    private static let lo = 0.7, hi = 1.5   // clamp: a single window can't distort much
    private static let maxMedianErrorPP = 20.0
    private static let resetDropPP = 25.0   // usage must drop this much to count as a reset
    private static let resetJumpSecs = 3600.0   // reset-time advancing this far = a new window
    private static let minWindowSecs = 2.0 * 86_400   // only grade a window we watched most of

    /// Clear persisted and in-memory learning. Report any partial write failure.
    static func reset() -> Bool {
        lock.lock(); defer { lock.unlock() }
        var cleared = true
        do {
            try Data("{}".utf8).write(to: fileURL, options: .atomic)
            stats = [:]
            tracking = [:]
        } catch { cleared = false }
        do {
            try Data("{}".utf8).write(to: samplesURL, options: .atomic)
            samples = [:]
        } catch { cleared = false }
        return cleared
    }

    /// Correction multiplier for a window's projected *additional* usage.
    /// 1.0 (no-op) until enough resets have been graded.
    static func factor(_ key: String) -> Double {
        lock.lock(); defer { lock.unlock() }
        guard let s = stats[key] else { return 1 }
        return validatedFactor(rawFactor: s.factor, sampleCount: s.count,
                               samples: evidence(for: s, key: key),
                               evidenceStartedAt: s.evidenceStartedAt)
    }

    /// Do not grade a partially watched token forecast after switching to a
    /// provider-quota forecast for the same window.
    static func discardTracking(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        tracking.removeValue(forKey: key)
    }

    /// Call each refresh with a window's live state. Detects a reset (a sharp drop
    /// in usage) and finalises a predicted-vs-actual sample for the window that
    /// just ended.
    static func observe(key: String, resetAt: Date?, currentUsed: Double, predictedFinalUsed rawDemand: Double?) {
        // A quota reading can verify exhaustion, but never how much unmet demand followed.
        let predictedFinalUsed = rawDemand.map { min(100, $0) }
        guard let resetAt else { return }
        let now = Date()
        lock.lock(); defer { lock.unlock() }
        guard var t = tracking[key] else {
            tracking[key] = Track(resetAt: resetAt, predicted: predictedFinalUsed ?? 0, peakUsed: currentUsed, started: now)
            return
        }
        // A genuine window reset shows up two ways: usage drops sharply, OR the
        // reported reset time jumps forward to a new window (>1h, which filters the
        // second-scale drift that — keyed naively — logged a bogus sample every
        // refresh and pinned the factor at its floor). The reset-time signal also
        // catches resets from low usage that a 25pp drop would miss (e.g. 20%→0%).
        let droppedSharply = currentUsed < t.peakUsed - resetDropPP
        let resetJumped = resetAt.timeIntervalSince(t.resetAt) > resetJumpSecs
        if droppedSharply || resetJumped {
            // Factors learned before we retained outcome evidence, or after a
            // poor recent track record, are not trustworthy. Start a new neutral
            // generation at this boundary rather than compounding stale bias.
            if let s = stats[key], shouldRestart(s, key: key) {
                stats[key] = Stat(factor: 1, count: 0, evidenceStartedAt: now)
                save()
                tracking[key] = Track(resetAt: resetAt, predicted: predictedFinalUsed ?? 0,
                                      peakUsed: currentUsed, started: now)
                return
            }
            // Grade the window that just ended, but only when we watched most of it
            // and had a real projection — never a partial window or relaunch churn.
            if t.predicted > 1, now.timeIntervalSince(t.started) > minWindowSecs {
                let ratio = t.peakUsed / t.predicted     // actual final / predicted final
                var s = stats[key] ?? Stat(factor: 1, count: 0, evidenceStartedAt: t.started)
                s.factor = min(hi, max(lo, s.factor * (1 + alpha * (ratio - 1))))
                s.count += 1
                stats[key] = s
                var list = samples[key] ?? []
                list.append(Sample(at: now, predicted: t.predicted, actual: t.peakUsed))
                samples[key] = list.suffix(maxSamples)
                save()
                saveSamples()
            }
            tracking[key] = Track(resetAt: resetAt, predicted: predictedFinalUsed ?? 0, peakUsed: currentUsed, started: now)
        } else {
            t.peakUsed = max(t.peakUsed, currentUsed)    // final used ≈ the peak before reset
            t.resetAt = resetAt                          // track the latest boundary (absorbs drift)
            if t.predicted <= 1, let p = predictedFinalUsed, p > 1 { t.predicted = p }  // capture first real projection
            tracking[key] = t
        }
    }

    /// Graded windows for a key, oldest first. Empty until a full window has both
    /// been forecast and completed, which is deliberate: claiming accuracy before
    /// we have measured any would be the exact thing this feature exists to avoid.
    static func accuracySamples(_ key: String) -> [Sample] {
        lock.lock(); defer { lock.unlock() }
        return samples[key] ?? []
    }

    /// Typical absolute error across graded windows, in percentage points, plus how
    /// many windows that is based on. nil until there is at least one.
    static func typicalError(_ key: String) -> (pp: Double, windows: Int)? {
        let s = accuracySamples(key)
        guard let median = medianAbsError(s) else { return nil }
        return (median, s.count)
    }

    /// Median absolute error, chosen over the mean so one wildly atypical window
    /// (a holiday, a runaway agent) cannot make the track record look bad or good.
    static func medianAbsError(_ samples: [Sample]) -> Double? {
        guard !samples.isEmpty else { return nil }
        let errors = samples.map { abs($0.errorPP) }.sorted()
        let mid = errors.count / 2
        return errors.count % 2 == 1 ? errors[mid] : (errors[mid - 1] + errors[mid]) / 2
    }

    /// A correction is evidence, not a default. Old factors that predate the
    /// accuracy log and factors with poor recent error both fail closed to 1.0.
    static func validatedFactor(rawFactor: Double, sampleCount: Int,
                                samples: [Sample], evidenceStartedAt: Date?) -> Double {
        guard evidenceStartedAt != nil, sampleCount >= minSamples,
              samples.count >= minSamples,
              let error = medianAbsError(samples), error <= maxMedianErrorPP else { return 1 }
        return min(hi, max(lo, rawFactor))
    }

    private static func evidence(for stat: Stat, key: String) -> [Sample] {
        guard let start = stat.evidenceStartedAt else { return [] }
        return (samples[key] ?? []).filter { $0.at >= start }
    }

    private static func shouldRestart(_ stat: Stat, key: String) -> Bool {
        guard stat.evidenceStartedAt != nil else { return true }
        let evidence = evidence(for: stat, key: key)
        return stat.count >= minSamples
            && (evidence.count < minSamples
                || (medianAbsError(evidence) ?? .infinity) > maxMedianErrorPP)
    }

    private static func loadSamples() -> [String: [Sample]] {
        let u = LocalFileStore.baseDirectory.appendingPathComponent("forecast-accuracy.json")
        guard let d = try? Data(contentsOf: u),
              let s = try? JSONDecoder().decode([String: [Sample]].self, from: d) else { return [:] }
        return s.mapValues { Array($0.suffix(maxSamples)) }
    }

    private static func saveSamples() {
        if let d = try? JSONEncoder().encode(samples) { try? d.write(to: samplesURL, options: .atomic) }
    }

    private static func loadStats() -> [String: Stat] {
        let u = LocalFileStore.baseDirectory.appendingPathComponent("forecast-calibration.json")
        guard let d = try? Data(contentsOf: u),
              let s = try? JSONDecoder().decode([String: Stat].self, from: d) else { return [:] }
        // Self-heal: a legit weekly cadence can't reach high sample counts, so an
        // implausible count means the old false-rollover bug corrupted the file. Drop it.
        return s.filter { $0.value.count <= 60 }
    }
    private static func save() {
        if let d = try? JSONEncoder().encode(stats) { try? d.write(to: fileURL, options: .atomic) }
    }
}
