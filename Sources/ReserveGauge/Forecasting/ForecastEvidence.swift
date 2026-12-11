import Foundation

/// A locally stored prediction that can be compared with the final observed
/// usage after its quota window closes. It intentionally contains percentages,
/// timestamps and the selected basis only: never prompts, transcript content or
/// token counts.
struct ForecastCheckpoint: Codable, Hashable {
    var provider: Provider
    var windowKind: WindowKind
    var resetAt: Date
    var forecastAt: Date
    var basis: ForecastBasis
    var currentUsed: Double
    var projectedUsed: Double
    var peakUsed: Double
    var lastObservedAt: Date?
    var actualUsed: Double?
    /// A closed but unscorable checkpoint remains visible as settled so it is
    /// never later mistaken for a pending result after a relaunch.
    var settledAt: Date?
    var limitId: String? = nil

    var isComplete: Bool { actualUsed != nil }
    var isSettled: Bool { settledAt != nil }
    var errorPP: Double? { actualUsed.map { $0 - min(100, projectedUsed) } }
}

/// Scores a forecast basis against every completed quota window still retained
/// in the snapshot store. Smart replays the dashboard selector with the quota evidence
/// known at each checkpoint. Historical token and effort inputs are not archived.
enum ForecastBacktest {
    struct Score: Hashable {
        var provider: Provider
        var windowKind: WindowKind
        var basis: ForecastBasis
        var checkpoints: Int
        var windows: Int
        var meanAbsoluteErrorPP: Double
        var medianAbsoluteErrorPP: Double
        var signedBiasPP: Double
    }

    struct Report: Hashable {
        var earliestSnapshot: Date?
        var latestSnapshot: Date?
        var retainedSnapshots: Int
        var completedWindows: Int
        var scores: [Score]
    }

    private static let evaluatedBases: [ForecastBasis] = [.last1h, .last3h, .last6h, .last24h, .sinceWindowStart, .smart]
    private static let checkpointOffsets: [TimeInterval] = [72 * 3600, 24 * 3600, 6 * 3600]
    private struct ScoreKey: Hashable {
        var provider: Provider
        var windowKind: WindowKind
        var basis: ForecastBasis
    }

    static func evaluate(snapshots: [UsageSnapshot], now: Date = Date()) -> Report {
        let sorted = snapshots.filter { $0.timestamp <= now && $0.usedPercent.isFinite }
            .sorted { $0.timestamp < $1.timestamp }
        // Match quota identity before splitting at reset. Interleaved accounts and
        // scoped limits must not supply one another's baselines or measured outcomes.
        var histories: [[UsageSnapshot]] = []
        for row in sorted {
            // The dashboard consumes only the main Codex account quota.
            if row.provider == .codex, row.source == "codex.app-server",
               let id = row.limitId, id != "codex" { continue }
            if let index = histories.firstIndex(where: {
                guard let first = $0.first else { return false }
                return first.provider == row.provider && first.windowKind == row.windowKind
                    && RecentQuotaForecast.sameQuota(first, as: row)
            }) {
                histories[index].append(row)
            } else {
                histories.append([row])
            }
        }
        var completed = 0
        var errors: [ScoreKey: [Double]] = [:]
        var windows: [ScoreKey: Set<String>] = [:]

        for (group, history) in histories.enumerated() {
            for series in windowSeries(in: history) {
                guard let last = series.last, let reset = last.resetAt, reset <= now else { continue }
                completed += 1
                let observed = series.filter { $0.timestamp <= reset }
                // A closed window is not necessarily a measured outcome. Use the
                // same near-reset evidence horizon as the forward-recorded ledger.
                guard let final = observed.last,
                      final.timestamp >= reset.addingTimeInterval(-6 * 3600) else { continue }
                let actual = observed.map(\.usedPercent).max() ?? 0
                var selected = Set<UUID>()
                for offset in checkpointOffsets {
                    let target = reset.addingTimeInterval(-offset)
                    guard let index = observed.indices.reversed().first(where: {
                        observed[$0].timestamp <= target && $0 > observed.startIndex
                    }) else { continue }
                    let snapshot = observed[index]
                    guard selected.insert(snapshot.id).inserted else { continue }
                    let prefix = Array(observed[...index])
                    for basis in evaluatedBases {
                        let result: ForecastResult
                        if basis == .smart {
                            let known = Array(history.prefix { $0.timestamp <= snapshot.timestamp })
                            let alongsideAggregate = snapshot.windowKind == .weekly && sorted.contains {
                                $0.provider == snapshot.provider && $0.windowKind == .sevenDay
                                    && $0.accountKey == snapshot.accountKey && $0.timestamp <= snapshot.timestamp
                            }
                            result = ForecastEngine.selection(
                                provider: snapshot.provider, window: snapshot.windowKind, snapshots: known,
                                basis: basis, now: snapshot.timestamp, allowCalibration: !alongsideAggregate
                            ).forecast
                        } else {
                            result = ForecastEngine.forecast(provider: snapshot.provider, window: snapshot.windowKind,
                                                             snapshots: prefix, basis: basis, now: snapshot.timestamp)
                        }
                        guard let projected = result.projectedUsedAtReset, projected.isFinite else { continue }
                        let key = ScoreKey(provider: snapshot.provider, windowKind: snapshot.windowKind, basis: basis)
                        errors[key, default: []].append(actual - min(100, projected))
                        windows[key, default: []].insert("\(group)-\(windowKey(for: series))")
                    }
                }
            }
        }

        let scores = errors.compactMap { key, basisErrors -> Score? in
            guard !basisErrors.isEmpty else { return nil }
            let absolute = basisErrors.map(abs)
            let mean = absolute.reduce(0, +) / Double(absolute.count)
            let bias = basisErrors.reduce(0, +) / Double(basisErrors.count)
            return Score(provider: key.provider, windowKind: key.windowKind, basis: key.basis,
                         checkpoints: basisErrors.count, windows: windows[key]?.count ?? 0,
                         meanAbsoluteErrorPP: mean,
                         medianAbsoluteErrorPP: median(absolute), signedBiasPP: bias)
        }
        return Report(earliestSnapshot: sorted.first?.timestamp,
                      latestSnapshot: sorted.last?.timestamp,
                      retainedSnapshots: sorted.count,
                      completedWindows: completed,
                      scores: scores)
    }

    /// Split a provider/window series at the same reset signals the live
    /// forecaster uses, so no benchmark gets to see a later quota window.
    private static func windowSeries(in sorted: [UsageSnapshot]) -> [[UsageSnapshot]] {
        guard let first = sorted.first else { return [] }
        var result: [[UsageSnapshot]] = []
        var current: [UsageSnapshot] = [first]
        for snapshot in sorted.dropFirst() {
            let previous = current.last!
            let dropped = snapshot.usedPercent < previous.usedPercent - BurnRateCalculator.resetDropThreshold
            let resetMoved: Bool
            if let a = previous.resetAt, let b = snapshot.resetAt {
                resetMoved = abs(b.timeIntervalSince(a)) > BurnRateCalculator.resetTimeChangeThreshold
            } else {
                resetMoved = false
            }
            if dropped || resetMoved {
                result.append(current)
                current = [snapshot]
            } else {
                current.append(snapshot)
            }
        }
        result.append(current)
        return result
    }

    static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }

    private static func windowKey(for series: [UsageSnapshot]) -> String {
        guard let first = series.first else { return "empty" }
        return "\(first.provider.rawValue)-\(first.windowKind.rawValue)-\(Int((first.resetAt ?? first.timestamp).timeIntervalSince1970 / 600))"
    }
}

/// Records a few representative forecasts per quota window and settles them at
/// reset. The retained ledger is deliberately bounded so it improves evidence
/// without becoming another local usage-history archive.
enum ForecastLedger {
    private static let lock = NSLock()
    private static let url = LocalFileStore.baseDirectory.appendingPathComponent("forecast-ledger.json")
    // Antigravity checkpoints live in their own file so a downgrade to v1.0.139
    // keeps strictly decoded Codex/Claude accuracy history intact.
    private static let antigravityURL = LocalFileStore.baseDirectory.appendingPathComponent("forecast-ledger-antigravity.json")
    private static let retention: TimeInterval = 90 * 86_400
    private static let maxEntries = 480
    private static var entries = load()

    static func record(_ forecast: ForecastResult, observation: UsageSnapshot, now: Date = Date()) {
        let liveSource = (observation.provider == .codex && observation.source == "codex.app-server")
            || (observation.provider == .claude && ["claude.oauth", "claude.statusline"].contains(observation.source))
            || (observation.provider == .antigravity && observation.source == "antigravity.cli")
        guard let resetAt = forecast.resetAt,
              resetAt > now,
              observation.resetAt == resetAt,
              observation.provider == forecast.provider, observation.windowKind == forecast.windowKind,
              liveSource, observation.timestamp <= now,
              observation.usedPercent.isFinite, (0...100).contains(observation.usedPercent),
              let projected = forecast.projectedUsedAtReset, projected.isFinite else { return }
        lock.lock(); defer { lock.unlock() }
        let previous = entries
        settle(provider: forecast.provider, window: forecast.windowKind, limitId: observation.limitId,
               resetAt: resetAt, used: observation.usedPercent, observedAt: observation.timestamp, now: now)
        let horizon = bucket(for: resetAt.timeIntervalSince(now))
        guard !entries.contains(where: {
            $0.provider == forecast.provider && $0.windowKind == forecast.windowKind
                && (forecast.provider != .antigravity || $0.limitId == observation.limitId)
                && abs($0.resetAt.timeIntervalSince(resetAt)) <= BurnRateCalculator.resetTimeChangeThreshold
                && bucket(for: $0.resetAt.timeIntervalSince($0.forecastAt)) == horizon
        }) else {
            if entries != previous { save() }
            return
        }
        entries.append(ForecastCheckpoint(provider: forecast.provider, windowKind: forecast.windowKind,
                                          resetAt: resetAt, forecastAt: now, basis: forecast.basis,
                                          currentUsed: forecast.currentUsedPercent, projectedUsed: projected,
                                          peakUsed: observation.usedPercent, lastObservedAt: observation.timestamp,
                                          actualUsed: nil, settledAt: nil, limitId: observation.limitId))
        trim(now: now)
        save()
    }

    static func completed() -> [ForecastCheckpoint] {
        lock.lock(); defer { lock.unlock() }
        return entries.filter(\.isComplete)
    }

    static func reset() -> Bool {
        lock.lock(); defer { lock.unlock() }
        do {
            try Data("[]".utf8).write(to: url, options: .atomic)
            if FileManager.default.fileExists(atPath: antigravityURL.path) {
                try FileManager.default.removeItem(at: antigravityURL)
            }
            entries = []
            return true
        } catch { return false }
    }

    static func all() -> [ForecastCheckpoint] {
        lock.lock(); defer { lock.unlock() }
        return entries
    }

    static func reload() {
        lock.lock(); defer { lock.unlock() }
        entries = load()
    }

    private static func settle(provider: Provider, window: WindowKind, limitId: String?, resetAt: Date,
                               used: Double, observedAt: Date, now: Date) {
        for index in entries.indices where entries[index].provider == provider && entries[index].windowKind == window
            && (provider != .antigravity || entries[index].limitId == limitId) && !entries[index].isSettled {
            if abs(entries[index].resetAt.timeIntervalSince(resetAt)) <= BurnRateCalculator.resetTimeChangeThreshold {
                entries[index].peakUsed = max(entries[index].peakUsed, used)
                entries[index].lastObservedAt = max(entries[index].lastObservedAt ?? observedAt, observedAt)
            } else if resetAt > entries[index].resetAt + BurnRateCalculator.resetTimeChangeThreshold {
                // Forecast accuracy needs an observation near the end of the
                // quota window. A relaunch after a multi-day gap cannot turn the
                // old high-water mark into a claimed final outcome.
                if let lastObservedAt = entries[index].lastObservedAt,
                   lastObservedAt >= entries[index].resetAt.addingTimeInterval(-6 * 3600) {
                    entries[index].actualUsed = entries[index].peakUsed
                }
                entries[index].settledAt = now
            }
        }
        trim(now: now)
    }

    private static func bucket(for seconds: TimeInterval) -> Int {
        if seconds < 6 * 3600 { return 0 }
        if seconds < 24 * 3600 { return 1 }
        if seconds < 72 * 3600 { return 2 }
        return 3
    }

    private static func chronological(_ lhs: ForecastCheckpoint, _ rhs: ForecastCheckpoint) -> Bool {
        if lhs.forecastAt != rhs.forecastAt { return lhs.forecastAt < rhs.forecastAt }
        if lhs.resetAt != rhs.resetAt { return lhs.resetAt < rhs.resetAt }
        if lhs.provider.rawValue != rhs.provider.rawValue { return lhs.provider.rawValue < rhs.provider.rawValue }
        if (lhs.limitId ?? "") != (rhs.limitId ?? "") { return (lhs.limitId ?? "") < (rhs.limitId ?? "") }
        return lhs.windowKind.rawValue < rhs.windowKind.rawValue
    }

    private static func trim(now: Date) {
        let cutoff = now.addingTimeInterval(-retention)
        let retained = entries.filter { $0.forecastAt >= cutoff }
        let standard = retained.filter { $0.provider != .antigravity }
            .sorted(by: chronological)
            .suffix(maxEntries)
        let antigravity = retained.filter { $0.provider == .antigravity }
            .sorted(by: chronological)
            .suffix(maxEntries)
        entries = (Array(standard) + Array(antigravity)).sorted(by: chronological)
    }

    private struct LossyCheckpoint: Decodable {
        let value: ForecastCheckpoint?
        init(from decoder: Decoder) throws { value = try? ForecastCheckpoint(from: decoder) }
    }

    private static func load() -> [ForecastCheckpoint] {
        func decodeFile(_ fileURL: URL) -> [ForecastCheckpoint] {
            guard let data = try? Data(contentsOf: fileURL),
                  let decoded = try? JSONDecoder().decode([LossyCheckpoint].self, from: data) else { return [] }
            return decoded.compactMap(\.value)
        }
        let primary = decodeFile(url)
        let ag = decodeFile(antigravityURL)
        let needsMigration = primary.contains { $0.provider == .antigravity }
        var combined: [ForecastCheckpoint] = []
        var seen = Set<ForecastCheckpoint>()
        for checkpoint in primary + ag where seen.insert(checkpoint).inserted {
            combined.append(checkpoint)
        }
        combined.sort(by: chronological)
        if needsMigration { writeFiles(for: combined) }
        return combined
    }

    private static func save() {
        writeFiles(for: entries)
    }

    private static func writeFiles(for list: [ForecastCheckpoint]) {
        let standard = list.filter { $0.provider != .antigravity }
        let antigravity = list.filter { $0.provider == .antigravity }
        if antigravity.isEmpty {
            if FileManager.default.fileExists(atPath: antigravityURL.path) {
                try? FileManager.default.removeItem(at: antigravityURL)
            }
        } else {
            guard let data = try? JSONEncoder().encode(antigravity),
                  (try? data.write(to: antigravityURL, options: .atomic)) != nil else { return }
        }
        if let data = try? JSONEncoder().encode(standard) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
