import Foundation

/// Learns the user's PERSONAL quota-burn rate per effort level from their own
/// history, so the effort adjustment is grounded in measured performance rather
/// than a generic multiplier table.
///
/// Between two consecutive same-effort seven-day status-line readings (same
/// window, no reset in between) we observe Δused% over Δtokens — the real
/// quota-% per token at that effort. These accumulate into a small EWMA table.
/// The forecast then scales future burn by `rate[current] / rate[recent]`.
/// Until a level has enough samples we fall back to the generic multipliers.
enum ClaudeEffortCalibration {

    struct Rate: Codable, Equatable {
        var pctPerToken: Double
        var samples: Int
    }
    struct Store: Codable, Equatable {
        var byEffort: [String: Rate] = [:]
        var learnedUpTo: Date?
    }

    /// Ignore tiny deltas (used% is integer-coarse) and require real token burn.
    private static let minDeltaUsed = 1.0
    private static let minSamplesToTrust = 3
    private static let alpha = 0.35   // EWMA weight on the newest sample

    static var url: URL {
        LocalFileStore.baseDirectory.appendingPathComponent("claude-effort-rates.json")
    }

    static func reset() -> Bool {
        do {
            try encoder.encode(Store()).write(to: url, options: .atomic)
            return true
        } catch { return false }
    }

    static func load() -> Store {
        guard let data = try? Data(contentsOf: url),
              let s = try? decoder.decode(Store.self, from: data) else { return Store() }
        return s
    }
    private static func save(_ s: Store) {
        if let data = try? encoder.encode(s) { try? data.write(to: url, options: .atomic) }
    }

    /// Process the single most recent new same-effort reading pair (kept to one
    /// pair per refresh so we add at most a couple of transcript-scan keys).
    static func learn(snaps: [UsageSnapshot], history: UsageHistory) {
        let readings = snaps.filter {
            $0.provider == .claude && $0.windowKind == .sevenDay
                && $0.source == "claude.statusline" && $0.effortLevel != nil
        }.sorted { $0.timestamp < $1.timestamp }
        guard readings.count >= 2 else { return }
        let a = readings[readings.count - 2], b = readings[readings.count - 1]

        var store = load()
        if let last = store.learnedUpTo, b.timestamp <= last { return }
        defer { store.learnedUpTo = b.timestamp; save(store) }   // advance even if skipped

        guard let ea = a.effortLevel?.lowercased(), let eb = b.effortLevel?.lowercased(),
              ea == eb, a.resetAt == b.resetAt,
              b.usedPercent - a.usedPercent >= minDeltaUsed else { return }
        // Tokens burned strictly between the two readings.
        let tokens = history.rollingClaudeTokens(since: a.timestamp)
                   - history.rollingClaudeTokens(since: b.timestamp)
        guard tokens > 0 else { return }   // cache may be cold; retried next pair

        let rate = (b.usedPercent - a.usedPercent) / Double(tokens)
        var r = store.byEffort[eb] ?? Rate(pctPerToken: rate, samples: 0)
        r.pctPerToken = r.samples == 0 ? rate : r.pctPerToken * (1 - alpha) + rate * alpha
        r.samples += 1
        store.byEffort[eb] = r
    }

    /// Measured scale of `current` vs `recent` effort, or nil if either level
    /// lacks enough samples (caller then falls back to the generic multipliers).
    static func measuredScale(current: String?, recent: String?) -> Double? {
        guard let c = current?.lowercased(), let r = recent?.lowercased(), c != r else { return nil }
        let s = load()
        guard let rc = s.byEffort[c], let rr = s.byEffort[r],
              rc.samples >= minSamplesToTrust, rr.samples >= minSamplesToTrust,
              rr.pctPerToken > 0 else { return nil }
        return rc.pctPerToken / rr.pctPerToken
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d
    }()
}
