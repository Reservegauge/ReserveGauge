import Foundation

/// Decodable shapes for the Codex app-server `account/rateLimits/read` result,
/// validated against the v2 protocol schema (codex-cli 0.137).
///
/// Real shape:
///   result.rateLimits            -> a single bucket (the current limit)
///   result.rateLimitsByLimitId   -> { "codex": bucket, ... }
/// Each bucket carries `primary` (e.g. 5h) and `secondary` (e.g. weekly) windows.
/// `resetsAt` is epoch seconds (a number), not a string.

struct CodexRateLimitWindow: Decodable {
    var usedPercent: Double?
    var windowDurationMins: Double?
    var resetAt: Date?

    private enum CodingKeys: String, CodingKey {
        case usedPercent, windowDurationMins, resetsAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        usedPercent = try c.decodeIfPresent(Double.self, forKey: .usedPercent)
        windowDurationMins = try c.decodeIfPresent(Double.self, forKey: .windowDurationMins)
        if let n = try? c.decodeIfPresent(Double.self, forKey: .resetsAt) {
            resetAt = Date(timeIntervalSince1970: n > 5_000_000_000 ? n / 1000 : n)
        } else if let s = try? c.decodeIfPresent(String.self, forKey: .resetsAt) {
            resetAt = JSONLines.parseDate(s)
        }
    }
}

struct CodexRateLimitBucket: Decodable {
    var limitId: String?
    var limitName: String?
    var primary: CodexRateLimitWindow?
    var secondary: CodexRateLimitWindow?
    var planType: String?
    var rateLimitReachedType: String?
}

struct CodexRateLimitsPayload: Decodable {
    var rateLimits: CodexRateLimitBucket?
    var rateLimitsByLimitId: [String: CodexRateLimitBucket]?

    // This is transport provenance, never decoded from the response body.
    var isFullAccountRead = false
    private enum CodingKeys: String, CodingKey { case rateLimits, rateLimitsByLimitId }

    var hasFiveHourLimit: Bool? {
        guard isFullAccountRead, let account = allBuckets.first else { return nil }
        let windows = [account.primary, account.secondary].compactMap { $0 }
        if windows.contains(where: { $0.windowDurationMins.map(WindowKind.classify) == .fiveHour && $0.usedPercent != nil }) {
            return true
        }
        // A partial or unknown window cannot establish that the short cap is absent.
        guard windows.allSatisfy({ window in
            guard let mins = window.windowDurationMins, window.usedPercent != nil else { return false }
            let kind = WindowKind.classify(durationMins: mins)
            return kind == .sevenDay || kind == .monthly
        }) else { return nil }
        // Conflicting account representations provide no absence evidence.
        if let keyed = rateLimitsByLimitId?["codex"], [keyed.primary, keyed.secondary].contains(where: {
            $0?.windowDurationMins.map(WindowKind.classify) == .fiveHour
        }) { return nil }
        return false
    }

    /// The main account limit lives in the top-level `rateLimits` bucket.
    /// `rateLimitsByLimitId` carries secondary/experimental limits (e.g. a
    /// model-specific "Spark" limit at 0%) which share the same 5h/weekly
    /// window kinds, so tracking them too would corrupt the series. Prefer the
    /// single bucket; only fall back to the keyed map if it's absent.
    var allBuckets: [CodexRateLimitBucket] {
        for candidate in [rateLimits, rateLimitsByLimitId?["codex"]] {
            guard var account = candidate,
                  account.limitId == nil || account.limitId == "codex",
                  account.primary?.usedPercent != nil || account.secondary?.usedPercent != nil else { continue }
            if account.limitId == nil { account.limitId = "codex" }
            return [account]
        }
        return []
    }
}

enum CodexParsing {
    /// Build snapshots from a bucket: one per present window (primary + secondary).
    static func snapshots(from bucket: CodexRateLimitBucket, now: Date) -> [UsageSnapshot] {
        var out: [UsageSnapshot] = []
        for window in [bucket.primary, bucket.secondary].compactMap({ $0 }) {
            guard let used = window.usedPercent else { continue }
            let mins = window.windowDurationMins
            let kind = mins.map(WindowKind.classify) ?? .unknown
            out.append(UsageSnapshot(
                provider: .codex, timestamp: now, windowKind: kind,
                usedPercent: used,
                resetAt: window.resetAt,
                windowDurationMins: mins,
                limitId: bucket.limitId, limitName: bucket.limitName,
                planType: bucket.planType,
                rateLimitReachedType: bucket.rateLimitReachedType,
                source: "codex.app-server", sourceConfidence: .high
            ))
        }
        return out
    }
}
