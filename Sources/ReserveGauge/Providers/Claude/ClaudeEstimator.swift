import Foundation

/// Claude quota estimation when OAuth and status-line readings are stale.
///
/// Begin with the latest usable live quota reading and use transcript token
/// burn to estimate how much quota has been used since:
///
///   used_now ≈ last_live_used + (tokens burned since) × (personal % per token)
///
/// The personal "% per token" is learned from the live reading itself
/// (used% ÷ tokens consumed in that window so far), so estimates stay grounded
/// in a percentage the user was genuinely at. Estimates are tagged
/// `claude.transcript` / low confidence so the UI can label them "estimated".
enum ClaudeEstimator {

    /// A live reading is considered fresh for this long; after it, we estimate.
    static let staleAfter: TimeInterval = 20 * 60

    /// Snapshot sources that carry REAL quota percentages (vs transcript
    /// estimates): the terminal status line, and the OAuth usage endpoint.
    static let liveSources: Set<String> = ["claude.statusline", ClaudeOAuthUsage.source]

    // MARK: - Anchor (persisted)

    struct WindowAnchor: Codable {
        var usedPercent: Double
        var pctPerToken: Double
        var resetAt: Date
        var windowDurationMins: Double
        var capturedAt: Date
        var accountScopeStartedAt: Date?
    }
    struct Anchor: Codable {
        var accountKey: String?
        var scopeStartedAt: Date?
        var fiveHour: WindowAnchor?
        var sevenDay: WindowAnchor?
    }

    private static var anchorURL: URL {
        LocalFileStore.baseDirectory.appendingPathComponent("claude-anchor.json")
    }

    /// Clear learned quota anchors while retaining the current account boundary.
    static func reset() -> Bool {
        let old = loadAnchor()
        do {
            try encoder.encode(Anchor(accountKey: old.accountKey, scopeStartedAt: old.scopeStartedAt))
                .write(to: anchorURL, options: .atomic)
            return true
        } catch { return false }
    }

    static func loadAnchor() -> Anchor {
        guard let data = try? Data(contentsOf: anchorURL),
              let a = try? decoder.decode(Anchor.self, from: data) else { return Anchor() }
        return a
    }

    /// Account transitions invalidate the old token-to-quota calibration, while
    /// fresh status-line observations can immediately establish a new anchor.
    @discardableResult
    static func useAccountScope(key: String?, since: Date?) -> Bool {
        let anchor = loadAnchor()
        // An absent profile is not evidence of an account change. Preserve the
        // persisted anchor, but don't apply a known account's estimate to an
        // unidentified credential. Untagged/legacy bridge-only use still works.
        guard let key else { return anchor.accountKey == nil }
        guard anchor.accountKey != key else { return true }
        return saveAnchor(Anchor(accountKey: key, scopeStartedAt: since))
    }

    static func scopeStart(forVerifiedKey key: String, now: Date) -> Date {
        let anchor = loadAnchor()
        return anchor.accountKey == key ? anchor.scopeStartedAt ?? now : now
    }

    @discardableResult
    private static func saveAnchor(_ anchor: Anchor) -> Bool {
        do {
            try encoder.encode(anchor).write(to: anchorURL, options: .atomic)
            return true
        } catch {
            AppLogger.shared.warn("Could not save the Claude quota anchor.")
            return false
        }
    }

    // MARK: - Current settings (written by the bridge every render)

    /// The user's live model/effort/thinking, independent of quota readings.
    struct CurrentSettings: Codable, Equatable {
        var modelId: String?
        var modelDisplayName: String?
        var effortLevel: String?
        var thinkingEnabled: Bool?
        var capturedAt: Date?
        var metadataSource: String? = nil
        var isMixed: Bool? = nil
        var speedMode: String? = nil
    }

    static var currentSettingsURL: URL {
        LocalFileStore.baseDirectory.appendingPathComponent("claude-meta.json")
    }

    static func loadCurrentSettings() -> CurrentSettings? {
        guard let data = try? Data(contentsOf: currentSettingsURL),
              let s = try? decoder.decode(CurrentSettings.self, from: data) else { return nil }
        return s
    }

    /// Prefer fresh, typed assistant settings over old bridge metadata. A model
    /// change cannot carry the previous model's effort into the new session.
    static func mergingCurrentSettings(_ meta: CurrentSettings?,
        transcript: (id: String, at: Date, effort: String?, isMixed: Bool)?,
        now: Date = Date(), since: Date? = nil) -> CurrentSettings? {
        func fresh(_ at: Date?) -> Bool {
            guard let at else { return false }
            return at <= now && now.timeIntervalSince(at) <= 3600 && at >= (since ?? .distantPast)
        }
        var bridge = fresh(meta?.capturedAt) ? meta : nil
        bridge?.metadataSource = "claude.statusline"
        guard let transcript, fresh(transcript.at) else { return bridge }
        var chosen: CurrentSettings
        if let bridge, let at = bridge.capturedAt, at >= transcript.at { chosen = bridge }
        else {
            chosen = CurrentSettings(modelId: transcript.id, modelDisplayName: displayName(forModelId: transcript.id),
                effortLevel: transcript.effort, thinkingEnabled: nil, capturedAt: transcript.at,
                metadataSource: "claude.transcript", isMixed: transcript.isMixed)
        }
        if transcript.isMixed || (bridge.map {
            now.timeIntervalSince($0.capturedAt!) <= 900 && now.timeIntervalSince(transcript.at) <= 900 &&
                ($0.modelId != transcript.id || $0.effortLevel != transcript.effort)
        } ?? false) { chosen.isMixed = true }
        return chosen
    }

    /// Apply context to a new quota reading only. No historical rows are filled
    /// from current settings. Presentation can use a newer setting than its quota.
    static func withCurrentSettings(_ snapshot: UsageSnapshot, settings: CurrentSettings?,
                                    now: Date, forCollection: Bool) -> UsageSnapshot {
        guard snapshot.provider == .claude, let account = snapshot.accountKey, !account.isEmpty,
              let settings, let at = settings.capturedAt, at <= now,
              now.timeIntervalSince(at) <= 3600, at >= (snapshot.metadataAt ?? .distantPast),
              !forCollection || at <= snapshot.timestamp else { return snapshot }
        var copy = snapshot
        copy.modelId = settings.modelId
        copy.modelDisplayName = settings.modelDisplayName
        copy.effortLevel = settings.effortLevel
        copy.thinkingEnabled = settings.thinkingEnabled
        copy.speedMode = settings.speedMode
        copy.metadataAt = at
        let source = settings.metadataSource ?? "claude.statusline"
        copy.metadataSource = settings.isMixed == true ? source + ".mixed" : source
        return copy
    }

    /// "claude-fable-5[1m]" → "Fable 5 (1M context)"; "claude-opus-4-8" →
    /// "Opus 4.8". Date suffixes like -20251001 are dropped.
    static func displayName(forModelId id: String) -> String {
        var s = id
        var oneM = false
        if s.hasSuffix("[1m]") { oneM = true; s = String(s.dropLast(4)) }
        if s.hasPrefix("claude-") { s = String(s.dropFirst(7)) }
        var words: [String] = []
        var version: [String] = []
        for part in s.split(separator: "-").map(String.init) {
            if part.allSatisfy(\.isNumber) {
                if part.count >= 8 { continue }   // date stamp
                version.append(part)
            } else {
                if !version.isEmpty { words.append(version.joined(separator: ".")); version = [] }
                words.append(part.prefix(1).uppercased() + part.dropFirst())
            }
        }
        if !version.isEmpty { words.append(version.joined(separator: ".")) }
        let name = words.joined(separator: " ")
        return oneM ? name + " (1M context)" : name
    }

    // MARK: - Reset detection

    /// A fresh reading signals a quota reset when used% drops sharply or the
    /// reset time jumps to a new window. Shares thresholds with the burn-rate
    /// series splitter so both paths agree on what counts as a reset.
    static func isReset(prior: WindowAnchor, live: UsageSnapshot) -> Bool {
        if live.usedPercent <= prior.usedPercent - BurnRateCalculator.resetDropThreshold { return true }
        if let lr = live.resetAt,
           lr.timeIntervalSince(prior.resetAt) > BurnRateCalculator.resetTimeChangeThreshold { return true }
        return false
    }

    // MARK: - Calibrate from a live reading

    /// Replay fresh aggregate observations in timestamp order. A newly scoped
    /// account can learn from two readings and a newer reset wins over old quota.
    static func calibrate(from snapshots: [UsageSnapshot], history: UsageHistory, now: Date) {
        let fresh = snapshots.filter { live in
            let age = now.timeIntervalSince(live.timestamp)
            return live.provider == .claude
                && (live.windowKind == .fiveHour || live.windowKind == .sevenDay)
                && (live.limitId == nil || live.limitId == "claude-" + live.windowKind.rawValue)
                && liveSources.contains(live.source) && age >= 0 && age < staleAfter
        }.sorted { $0.timestamp < $1.timestamp }
        guard !fresh.isEmpty else { return }

        var anchor = loadAnchor()
        var changed = false
        for live in fresh {
            let prior = live.windowKind == .fiveHour ? anchor.fiveHour : anchor.sevenDay
            guard let window = calibratedWindow(from: live, prior: prior, scopeStart: anchor.scopeStartedAt,
                                                history: history) else { continue }
            if live.windowKind == .fiveHour {
                anchor.fiveHour = window
            } else {
                anchor.sevenDay = window
            }
            changed = true
        }
        if changed { saveAnchor(anchor) }
    }

    private static func calibratedWindow(from live: UsageSnapshot, prior: WindowAnchor?,
                                         scopeStart: Date?, history: UsageHistory) -> WindowAnchor? {
        guard let resetAt = live.resetAt, resetAt > live.timestamp,
              let mins = live.windowDurationMins, mins.isFinite, mins > 0,
              live.usedPercent.isFinite, live.usedPercent >= 0 else { return nil }
        if let prior, prior.capturedAt >= live.timestamp { return nil }
        // Reset-aware: if the fresh reading is far below the stored anchor (or its
        // reset jumped to a new window), the quota reset — recalibrate cleanly from
        // the new reading rather than carrying the old % forward.
        if let prior, isReset(prior: prior, live: live) {
            AppLogger.shared.info(
                "Claude \(live.windowKind.rawValue) reset detected: " +
                "\(Int(prior.usedPercent))% → \(Int(live.usedPercent))%; recalibrating.")
        }
        let windowStart = resetAt.addingTimeInterval(-mins * 60)
        let scopedStart = max(windowStart, scopeStart ?? windowStart)
        let rate: Double
        if scopedStart > windowStart {
            // A newly selected account may already have used quota elsewhere.
            // Learn only the delta between two observations within this scope.
            if let prior, !isReset(prior: prior, live: live) {
                let burned = history.rollingClaudeTokens(since: max(prior.capturedAt, scopedStart))
                let delta = live.usedPercent - prior.usedPercent
                rate = burned > 0 && delta > 0 ? delta / Double(burned) : prior.pctPerToken
            } else { rate = 0 }
        } else {
            let tokens = history.rollingClaudeTokens(since: scopedStart)
            rate = tokens > 0 ? live.usedPercent / Double(tokens) : 0
        }
        return WindowAnchor(usedPercent: live.usedPercent, pctPerToken: rate,
                            resetAt: resetAt, windowDurationMins: mins,
                            capturedAt: live.timestamp, accountScopeStartedAt: scopeStart)
    }

    // MARK: - Estimate

    static func estimatedFiveHourResetAt(anchor: WindowAnchor, now: Date) -> Date? {
        anchor.resetAt > now ? anchor.resetAt : nil
    }

    static func estimatedFiveHourWindowStart(anchor: WindowAnchor, now: Date) -> Date {
        let rollingStart = now.addingTimeInterval(-anchor.windowDurationMins * 60)
        return anchor.resetAt <= now ? max(rollingStart, anchor.resetAt) : rollingStart
    }

    /// Estimated snapshots for windows we have an anchor for. Empty if we've
    /// never seen a live reading (we won't invent a quota with no basis).
    static func estimatedSnapshots(history: UsageHistory, now: Date = Date()) -> [UsageSnapshot] {
        let a = loadAnchor()
        var out: [UsageSnapshot] = []
        if let w = a.fiveHour, usable(w, rolling: true, now: now) { out.append(estimateFiveHour(w, accountKey: a.accountKey, history: history, now: now)) }
        if let w = a.sevenDay, usable(w, rolling: false, now: now) { out.append(estimateSevenDay(w, accountKey: a.accountKey, history: history, now: now)) }
        return out
    }

    /// Zero is the sentinel for a rate not yet learned from two scoped readings,
    /// not evidence that no tokens consume quota. Keep only the still-valid live baseline.
    private static func usable(_ anchor: WindowAnchor, rolling: Bool, now: Date) -> Bool {
        guard anchor.pctPerToken.isFinite, anchor.pctPerToken >= 0 else { return false }
        if anchor.pctPerToken > 0 { return true }
        guard now >= anchor.capturedAt, now < anchor.resetAt else { return false }
        if rolling {
            let start = anchor.accountScopeStartedAt ?? anchor.capturedAt
            return now < start.addingTimeInterval(anchor.windowDurationMins * 60)
        }
        return true
    }

    /// 5h is a rolling window: recompute % directly from tokens in the last 5h.
    private static func estimateFiveHour(_ w: WindowAnchor, accountKey: String?, history: UsageHistory, now: Date) -> UsageSnapshot {
        let windowStart = estimatedFiveHourWindowStart(anchor: w, now: now)
        let used: Double
        if w.pctPerToken == 0 {
            used = w.usedPercent
        } else if let scope = w.accountScopeStartedAt, scope > windowStart, now < w.resetAt {
            let burned = history.rollingClaudeTokens(since: max(w.capturedAt, scope))
            used = NumberFormatting.clampPercent(w.usedPercent + Double(burned) * w.pctPerToken)
        } else {
            let tokens = history.rollingClaudeTokens(since: max(windowStart, w.accountScopeStartedAt ?? windowStart))
            used = NumberFormatting.clampPercent(Double(tokens) * w.pctPerToken)
        }
        return snapshot(window: .fiveHour, used: used,
                        resetAt: estimatedFiveHourResetAt(anchor: w, now: now),
                        durationMins: w.windowDurationMins, accountKey: accountKey, now: now)
    }

    /// Weekly window resets on a schedule: extrapolate from the anchor's % plus
    /// burn since it was captured; if the reset has passed, count the new window.
    private static func estimateSevenDay(_ w: WindowAnchor, accountKey: String?, history: UsageHistory, now: Date) -> UsageSnapshot {
        let used: Double
        var resetAt = w.resetAt
        if now < w.resetAt {
            let burned = history.rollingClaudeTokens(since: w.capturedAt)
            used = NumberFormatting.clampPercent(w.usedPercent + Double(burned) * w.pctPerToken)
        } else {
            // Roll forward whole windows past the last known reset.
            let period = w.windowDurationMins * 60
            let elapsed = now.timeIntervalSince(w.resetAt)
            let cycles = (elapsed / period).rounded(.down) + 1
            resetAt = w.resetAt.addingTimeInterval(cycles * period)
            let windowStart = resetAt.addingTimeInterval(-period)
            let tokens = history.rollingClaudeTokens(since: windowStart)
            used = NumberFormatting.clampPercent(Double(tokens) * w.pctPerToken)
        }
        return snapshot(window: .sevenDay, used: used, resetAt: resetAt,
                        durationMins: w.windowDurationMins, accountKey: accountKey, now: now)
    }

    private static func snapshot(window: WindowKind, used: Double, resetAt: Date?,
                                 durationMins: Double, accountKey: String?, now: Date) -> UsageSnapshot {
        UsageSnapshot(
            provider: .claude,
            timestamp: now,
            windowKind: window,
            usedPercent: used,
            resetAt: resetAt,
            windowDurationMins: durationMins,
            accountKey: accountKey,
            limitName: window == .fiveHour ? "fiveHour" : "sevenDay",
            source: "claude.transcript",
            sourceConfidence: .low
        )
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d
    }()
}
