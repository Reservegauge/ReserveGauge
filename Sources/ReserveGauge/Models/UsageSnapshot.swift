import Foundation

/// A single point-in-time observation of usage for a provider+window.
/// Snapshots are appended to local NDJSON storage and used to build forecasts.
struct UsageSnapshot: Codable, Identifiable, Hashable {
    var id: UUID
    var provider: Provider
    var timestamp: Date
    var windowKind: WindowKind

    var usedPercent: Double
    var remainingPercent: Double

    var resetAt: Date?
    var windowDurationMins: Double?

    /// Local account provenance; nil for legacy or unidentifiable readings.
    var accountKey: String?

    /// Session context provenance is separate from quota confidence. Historical
    /// unknown metadata must never be reconstructed from today's settings.
    var metadataSource: String?
    var metadataAt: Date?

    var limitId: String?
    var limitName: String?

    var modelId: String?
    var modelDisplayName: String?

    var effortLevel: String?
    var thinkingEnabled: Bool?
    var speedMode: String?
    var planType: String?
    /// Present only on an authoritative Codex account quota read.
    var codexHasFiveHourLimit: Bool? = nil
    /// Set on the weekly OAuth reading when Ultra reports no session quota.
    var claudeFiveHourLimitAbsent: Bool? = nil

    var rateLimitReachedType: String?

    /// Free-form source tag, e.g. "demo", "codex.app-server", "claude.statusline".
    var source: String
    var sourceConfidence: SourceConfidence

    init(
        id: UUID = UUID(),
        provider: Provider,
        timestamp: Date,
        windowKind: WindowKind,
        usedPercent: Double,
        remainingPercent: Double? = nil,
        resetAt: Date? = nil,
        windowDurationMins: Double? = nil,
        accountKey: String? = nil,
        limitId: String? = nil,
        limitName: String? = nil,
        modelId: String? = nil,
        modelDisplayName: String? = nil,
        effortLevel: String? = nil,
        thinkingEnabled: Bool? = nil,
        speedMode: String? = nil,
        planType: String? = nil,
        rateLimitReachedType: String? = nil,
        source: String,
        sourceConfidence: SourceConfidence = .medium,
        metadataSource: String? = nil, metadataAt: Date? = nil
    ) {
        self.id = id
        self.provider = provider
        self.timestamp = timestamp
        self.windowKind = windowKind
        self.usedPercent = usedPercent
        self.remainingPercent = remainingPercent ?? max(0, 100 - usedPercent)
        self.resetAt = resetAt
        self.windowDurationMins = windowDurationMins
        self.accountKey = accountKey
        self.metadataSource = metadataSource
        self.metadataAt = metadataAt
        self.limitId = limitId
        self.limitName = limitName
        self.modelId = modelId
        self.modelDisplayName = modelDisplayName
        self.effortLevel = effortLevel
        self.thinkingEnabled = thinkingEnabled
        self.speedMode = speedMode
        self.planType = planType
        self.rateLimitReachedType = rateLimitReachedType
        self.source = source
        self.sourceConfidence = sourceConfidence
    }

    /// Legacy readings remain exportable but cannot be assigned to a known account.
    /// Unidentified providers retain their untagged data; signing out hides tagged data.
    func belongsToAccount(_ activeKey: String?, unattributedSince: Date? = nil) -> Bool {
        if provider == .claude, accountKey == nil, let since = unattributedSince {
            return timestamp >= since && (source == "claude.statusline" || source == "claude.oauth")
        }
        return accountKey == activeKey
    }

    /// Latest full account reading wins. Partial updates and legacy samples
    /// carry no availability evidence. Equal persisted timestamps retain write order.
    static func latestCodexFiveHourEvidence(in readings: [Self], accountKey: String) -> Self? {
        var latest: Self?
        for reading in readings where reading.provider == .codex && reading.source == "codex.app-server"
            && reading.accountKey == accountKey && reading.codexHasFiveHourLimit != nil {
            if latest.map({ reading.timestamp >= $0.timestamp }) ?? true { latest = reading }
        }
        return latest
    }

    /// The first short-window reading after a weekly-only response is a
    /// change in quota availability, even when its usage matches an older row.
    func restoresClaudeFiveHour(since previous: UsageSnapshot, weekly: UsageSnapshot?) -> Bool {
        guard provider == .claude, windowKind == .fiveHour, source == "claude.oauth",
              let accountKey, let weekly, weekly.accountKey == accountKey,
              weekly.claudeFiveHourLimitAbsent == true else { return false }
        return previous.timestamp <= weekly.timestamp && weekly.timestamp <= timestamp
    }

    /// Window start time, derived from reset time and duration if both are known.
    var windowStart: Date? {
        guard let resetAt, let mins = windowDurationMins else { return nil }
        return resetAt.addingTimeInterval(-mins * 60)
    }

    /// Data-driven label from the actual reported window length (e.g. "5h",
    /// "5d", "7d", "30d"), so a provider with a 5-day cap shows "5d", not "7d".
    var windowLabel: String {
        guard let mins = windowDurationMins, mins > 0 else { return windowKind.displayName }
        let hours = mins / 60
        if hours < 24 { return "\(Int(hours.rounded()))h" }
        return "\(Int((hours / 24).rounded()))d"
    }

    /// True when two snapshots carry identical content, ignoring the per-instance
    /// `id` and the `timestamp`. Used to dedupe the append-only store so only a
    /// genuine change (usage, reset, model, effort, Fast Mode, source, …) writes
    /// a new row — no field is silently excluded from the comparison.
    func sameContent(as other: UsageSnapshot) -> Bool {
        var o = other
        o.id = id
        o.timestamp = timestamp
        // JSONLines stores ISO-8601 dates to whole seconds. A fractional
        // session timestamp must not defeat quota deduplication after reload.
        var current = self
        current.metadataAt = metadataAt.map { Date(timeIntervalSince1970: floor($0.timeIntervalSince1970)) }
        o.metadataAt = o.metadataAt.map { Date(timeIntervalSince1970: floor($0.timeIntervalSince1970)) }
        return current == o
    }
}
