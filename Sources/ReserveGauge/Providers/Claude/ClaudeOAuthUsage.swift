import Foundation

struct ClaudeResetGrant: Equatable {
    let count: Int
    let expiresAt: Date?

    static func parse(_ response: [String: Any], now: Date) -> [Self] {
        guard let program = response["cedar_ember"] as? [String: Any],
              program["eligible"] as? Bool == true,
              let grants = program["grants"] as? [[String: Any]] else { return [] }
        return grants.compactMap { grant in
            guard let count = grant["resets_left"] as? Int, count > 0 else { return nil }
            guard let value = grant["ends_at"], !(value is NSNull) else {
                return Self(count: count, expiresAt: nil)
            }
            guard let date = value as? String, let expiry = JSONLines.parseDate(date), expiry > now else { return nil }
            return Self(count: count, expiresAt: expiry)
        }.sorted { ($0.expiresAt ?? .distantFuture) < ($1.expiresAt ?? .distantFuture) }
    }
}

/// Live Claude quota via the same OAuth credential Claude Code stores in the
/// macOS Keychain ("Claude Code-credentials"). This is what makes ReserveGauge
/// sync for Desktop-app users who never render a terminal status line.
///
/// Token policy: read Claude Code's current access token only. Claude Code owns
/// renewal; ReserveGauge never exchanges refresh tokens or writes credentials.
/// Tokens are sent only to Anthropic's read-only usage/profile endpoints. The
/// status-line bridge and transcript estimator remain available between reads.
enum ClaudeOAuthUsage {

    static let source = "claude.oauth"
    private static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!

    enum Status: Equatable, Error {
        case ok(windows: Int)
        case tokenExpired
        case noCredential
        case httpError(Int)
        case parseError
        case networkError(String)

        var label: String {
            switch self {
            case .ok(let n): return "ok (\(n) windows)"
            case .tokenExpired: return "token expired; waiting for Claude Code to renew it"
            case .noCredential: return "no Claude Code credential in Keychain"
            case .httpError(let c): return "HTTP \(c)"
            case .parseError: return "unrecognised response shape"
            case .networkError(let e): return "network: \(e)"
            }
        }
    }

    /// Last fetch status, for diagnostics (read on main).
    private(set) static var lastStatus: Status?

    /// Probe at the caller's request: Claude Code may sign in after our launch.
    static var credentialExists: Bool { readCredential() != nil }

    /// The account's plan from the credential ("pro", "max", "team",
    /// "enterprise", …). For team/enterprise the OAuth token reports its OWN
    /// Claude Code allocation, which differs from the shared account usage panel.
    ///
    /// Cached as a side effect of `readCredential()` (the fetch path) — never
    /// read from the Keychain on demand: spawning /usr/bin/security blocks on
    /// `waitUntilExit`, which pumps the run loop; inside a lazy `static let`
    /// evaluated from a SwiftUI body that re-entered its own dispatch_once and
    /// crashed (SIGTRAP). Worst case this is nil for the first render and the
    /// team caption appears one refresh later. Lock-guarded: written from the
    /// background fetch queue, read from the main/compute queues.
    private static let subLock = NSLock()
    private static var _subscriptionType: String?
    private static var _rateLimitTier: String?
    private static var _accountKey: String?
    private static var identityToken: String?
    private static var identityStartedAt: Date?
    static var subscriptionType: String? {
        subLock.lock(); defer { subLock.unlock() }; return _subscriptionType
    }
    /// The per-user rate-limit tier from the credential, e.g.
    /// "default_claude_max_5x". Present even on team tokens that carry their own
    /// individual allocation.
    static var rateLimitTier: String? {
        subLock.lock(); defer { subLock.unlock() }; return _rateLimitTier
    }
    static var accountKey: String? {
        subLock.lock(); defer { subLock.unlock() }; return _accountKey
    }
    static var accountScope: (key: String?, since: Date?) {
        subLock.lock(); defer { subLock.unlock() }; return (_accountKey, identityStartedAt)
    }

    private static func knownAccountKey(for token: String) -> String? {
        subLock.lock(); defer { subLock.unlock() }
        guard identityToken == token else {
            _accountKey = nil
            clearAccountUsage()
            return nil
        }
        return _accountKey
    }

    private static func setAccountInfo(subscriptionType: String?, rateLimitTier: String?, accountKey: String?) {
        subLock.lock()
        _subscriptionType = subscriptionType
        _rateLimitTier = rateLimitTier
        if _accountKey != accountKey { clearAccountUsage() }
        _accountKey = accountKey
        subLock.unlock()
    }
    /// True for team/enterprise plans, where the token reports its own Code
    /// allocation rather than the account's shared web usage panel.
    static var isPooledAccount: Bool {
        guard let t = subscriptionType?.lowercased() else { return false }
        return t.contains("team") || t.contains("enterprise")
    }

    /// True when the token carries a recognisable per-user rate-limit tier
    /// (Max / Pro / an Nx multiplier). When it does, the usage the API returns is
    /// THIS user's own allocation — safe to forecast even on a team plan. A seat
    /// with no tier, or an opaque/pooled one, returns false.
    static var hasPersonalLimit: Bool { personalTierLabel != nil }

    /// Forecasts are reliable on individual plans, and on team/enterprise plans
    /// that still expose a per-user tier. Only a team seat with NO per-user tier
    /// (genuinely pooled) can't be forecast.
    static var forecastsReliable: Bool { !isPooledAccount || hasPersonalLimit }

    /// Recognise explicit plan names. A usage multiplier alone does not identify Ultra.
    private static func isUltra(subscription: String?, tier: String?) -> Bool {
        if subscription?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "ultra" { return true }
        guard let tier else { return false }
        return tier.lowercased().split(whereSeparator: { $0 == "_" || $0 == "-" }).contains("ultra")
    }

    /// Friendly label for the per-user tier, e.g. "Max 5x" from
    /// "default_claude_max_5x"; nil when there is no tier.
    static var personalTierLabel: String? {
        let tier = rateLimitTier
        if isUltra(subscription: subscriptionType, tier: tier) { return "Ultra" }
        guard let t = tier?.lowercased(), !t.isEmpty else { return nil }
        let mult = t.range(of: #"\d+x"#, options: .regularExpression).map { String(t[$0]) }
        if t.contains("max") { return mult.map { "Max \($0)" } ?? "Max" }
        if t.contains("pro") { return "Pro" }
        return mult.map { "Limit \($0)" }
    }

    // MARK: - Keychain

    private struct Credential {
        var accountKey: String?
        var subscriptionType: String?
        var rateLimitTier: String?
        var accessToken: String
        var expiresAt: Date
    }

    /// Reuse the existing security CLI read route instead of requesting native
    /// app-specific access to Claude Code's item. Never log or persist its token.
    private static func readCredential() -> Credential? {
        // MCP-only entries can share the service name. Match the local user
        // account Claude Code uses for its default subscription credential.
        let query = ["find-generic-password", "-s", "Claude Code-credentials", "-a", NSUserName(), "-w"]
        let result = Shell.run("/usr/bin/security", query, timeout: 5)
        guard let result, result.exitCode == 0,
              let data = result.stdout.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = obj["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty,
              let expMs = oauth["expiresAt"] as? Double, expMs.isFinite else {
            setAccountInfo(subscriptionType: nil, rateLimitTier: nil, accountKey: nil)
            return nil
        }
        let cred = Credential(accountKey: knownAccountKey(for: token),
                              subscriptionType: oauth["subscriptionType"] as? String,
                              rateLimitTier: oauth["rateLimitTier"] as? String,
                              accessToken: token,
                              expiresAt: Date(timeIntervalSince1970: expMs / 1000))
        setAccountInfo(subscriptionType: cred.subscriptionType, rateLimitTier: cred.rateLimitTier,
                       accountKey: cred.accountKey)
        return cred
    }

    // MARK: - Fetch

    // AppState replaces providers on reconfiguration. Keep credential reads,
    // account identity and quota responses ordered across those instances.
    private static let fetchQueue = DispatchQueue(label: "reservegauge.claude.oauth", qos: .utility)

    /// Read quota with the current credential. An expired credential waits for
    /// Claude Code to renew it; every subsequent fetch reads the owner again.
    /// Completion always returns on the main thread.
    // Access only on fetchQueue. Never persist the access token or the profile body.
    private static var profileCache = ClaudeAccountIdentity.Cache()
    private typealias Transport = (URLRequest) -> (Data?, HTTPURLResponse?, Error?)

    private static func request(_ request: URLRequest) -> (Data?, HTTPURLResponse?, Error?) {
        let sem = DispatchSemaphore(value: 0)
        var result: (Data?, HTTPURLResponse?, Error?) = (nil, nil, nil)
        URLSession.shared.dataTask(with: request) { data, response, error in
            result = (data, response as? HTTPURLResponse, error)
            sem.signal()
        }.resume()
        sem.wait()
        return result
    }

    private static func accountProfile(token: String, now: Date, transport: Transport) -> ClaudeAccountIdentity.Profile? {
        profileCache.resolve(token: token, now: now) { request in
            let (body, response, _) = transport(request)
            return response?.statusCode == 200 ? body : nil
        }
    }

    static func fetch(completion: @escaping ([UsageSnapshot]) -> Void) {
        fetch(loadCredential: readCredential, transport: request, now: Date.init, completion: completion)
    }

    private static func fetch(loadCredential: @escaping () -> Credential?,
                              transport: @escaping Transport, now clock: @escaping () -> Date,
                              completion: @escaping ([UsageSnapshot]) -> Void) {
        fetchQueue.async {
            let now = clock()
            guard var cred = loadCredential() else {
                finish(.noCredential, [], completion); return
            }
            // Leave a 60-second margin, without consuming any refresh token.
            guard cred.expiresAt > now.addingTimeInterval(60) else {
                finish(.tokenExpired, [], completion); return
            }

            let profile = accountProfile(token: cred.accessToken, now: now, transport: transport)
            cred.accountKey = profile?.key
            let liveTier = profile?.rateLimitTier?.lowercased()
            let organization = profile?.organizationType?.lowercased()
            let ultra: Bool
            if organization == "claude_ultra" {
                ultra = true
            } else if let liveTier, !liveTier.isEmpty {
                // Anthropic migrated Max 20× to Ultra, yet the authenticated
                // consumer profile can still return the old billing tier.
                ultra = isUltra(subscription: nil, tier: liveTier)
                    || (organization == "claude_max" && liveTier == "default_claude_max_20x")
            } else {
                ultra = isUltra(subscription: cred.subscriptionType, tier: cred.rateLimitTier)
            }
            let verifiedScopeStart = cred.accountKey.map { ClaudeEstimator.scopeStart(forVerifiedKey: $0, now: now) }
            subLock.lock()
            // Only verified identity changes establish a new boundary. Reuse
            // persisted scope after relaunch or Claude Code credential renewal.
            if let verifiedScopeStart { identityStartedAt = verifiedScopeStart }
            if identityToken != cred.accessToken || _accountKey != cred.accountKey { clearAccountUsage() }
            identityToken = cred.accessToken
            _accountKey = cred.accountKey
            let liveSubscription = organization.flatMap { $0.hasPrefix("claude_") ? String($0.dropFirst(7)) : nil }
            _subscriptionType = ultra ? "ultra" : liveSubscription ?? cred.subscriptionType
            _rateLimitTier = liveTier ?? cred.rateLimitTier
            subLock.unlock()

            var req = URLRequest(url: usageURL, timeoutInterval: 10)
            req.setValue("Bearer \(cred.accessToken)", forHTTPHeaderField: "Authorization")
            req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")

            let result = transport(req)

            if let e = result.2 { finish(.networkError(e.localizedDescription), [], completion); return }
            guard let http = result.1 else { finish(.networkError("no response"), [], completion); return }
            guard http.statusCode == 200 else { finish(.httpError(http.statusCode), [], completion); return }
            guard let data = result.0,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                finish(.parseError, [], completion); return
            }

            let parsed = parse(obj, now: now)
            // Verified Ultra drops the session quota. An actual temporary cap
            // or an unrecognised non-null session payload still takes precedence.
            let reportsNoSession = ultra && cred.accountKey != nil && !hasSessionEntry(obj)
                && !parsed.contains { $0.windowKind == .fiveHour }
            let snaps = parsed.map { reading in
                var reading = reading
                reading.accountKey = cred.accountKey
                if ultra { reading.planType = "ultra" }
                if reportsNoSession, reading.windowKind == .sevenDay, let reset = reading.resetAt, reset > now {
                    reading.claudeFiveHourLimitAbsent = true
                }
                return reading
            }
            let grants = cred.accountKey == nil ? [] : ClaudeResetGrant.parse(obj, now: now)
            DispatchQueue.main.async { lastResetGrants = grants }
            parseExtraUsage(obj)
            // Privacy-safe shape log on first success so we can verify mapping.
            if case .none = lastStatusOnQueue, !snaps.isEmpty {
                AppLogger.shared.info("Claude OAuth usage keys: \(obj.keys.sorted().joined(separator: ","))")
            }
            finish(snaps.isEmpty ? .parseError : .ok(windows: snaps.count), snaps, completion)
        }
    }

    private static var lastStatusOnQueue: Status?
    private static func finish(_ s: Status, _ snaps: [UsageSnapshot],
                               _ completion: @escaping ([UsageSnapshot]) -> Void) {
        lastStatusOnQueue = s
        DispatchQueue.main.async {
            lastStatus = s
            if case .ok = s {} else {
                lastExtraUsage = nil
                lastResetGrants = []
            }
            completion(snaps)
        }
    }

    // MARK: - Extra usage (pre-paid overage balance, real money)

    typealias ExtraUsage = ClaudeExtraUsage
    /// Latest overage spend from a successful usage response (read on main).
    private(set) static var lastExtraUsage: ExtraUsage?

    private(set) static var lastResetGrants: [ClaudeResetGrant] = []

    private static func clearAccountUsage() {
        DispatchQueue.main.async {
            lastExtraUsage = nil
            lastResetGrants = []
        }
    }

    private static func parseExtraUsage(_ obj: [String: Any]) {
        let usage = ExtraUsage.parse(obj)
        DispatchQueue.main.async { lastExtraUsage = usage }
    }

    // MARK: - Parse (tolerant)

    private static let sessionKeys: Set<String> = ["five_hour", "current_session", "session"]

    private static func hasSessionEntry(_ obj: [String: Any]) -> Bool {
        func containsSession(_ fields: [String: Any]) -> Bool {
            fields.contains { sessionKeys.contains($0.key) && !($0.value is NSNull) }
        }
        return containsSession(obj) || obj.values.contains {
            ($0 as? [String: Any]).map(containsSession) ?? false
        }
    }

    /// Maps known window keys; tolerates schema drift by scanning any dict that
    /// carries a utilization-like field.
    private static func parse(_ obj: [String: Any], now: Date) -> [UsageSnapshot] {
        var out: [UsageSnapshot] = []
        func windowKind(_ key: String) -> (WindowKind, Double)? {
            if sessionKeys.contains(key) { return (.fiveHour, 300) }
            switch key {
            case "seven_day", "weekly", "seven_day_overall": return (.sevenDay, 10080)
            default: return nil
            }
        }
        func usedPercent(_ d: [String: Any]) -> Double? {
            for k in ["utilization", "used_percentage", "used_pct", "percent_used", "percent"] {
                if let v = d[k] as? Double { return v }
                if let v = d[k] as? Int { return Double(v) }
            }
            return nil
        }
        func resetDate(_ d: [String: Any]) -> Date? {
            guard let v = d["resets_at"] else { return nil }
            if let s = v as? String { return JSONLines.parseDate(s) }
            if let n = v as? Double { return Date(timeIntervalSince1970: n > 5_000_000_000 ? n / 1000 : n) }
            return nil
        }
        // Window dicts can sit at the top level or nested one level down.
        var candidates: [(String, [String: Any])] = obj.compactMap { k, v in (v as? [String: Any]).map { (k, $0) } }
        for (_, v) in candidates {
            for (k2, v2) in v { if let d = v2 as? [String: Any] { candidates.append((k2, d)) } }
        }
        for (key, dict) in candidates {
            guard let (kind, mins) = windowKind(key), let used = usedPercent(dict) else { continue }
            guard !out.contains(where: { $0.windowKind == kind }) else { continue }
            let clamped = min(100, max(0, used))
            out.append(UsageSnapshot(
                provider: .claude,
                timestamp: now,
                windowKind: kind,
                usedPercent: clamped,
                resetAt: resetDate(dict),
                windowDurationMins: mins,
                limitName: kind == .fiveHour ? "fiveHour" : "sevenDay",
                source: source,
                sourceConfidence: .high
            ))
        }
        // Team/enterprise plans also single out one model with its own weekly
        // limit (e.g. Fable) alongside the all-models weekly total. Anthropic
        // reports this in a `limits` array whose scoped entry carries the
        // model's display name directly, so any model Anthropic singles out
        // shows up here with no code change.
        if let limits = obj["limits"] as? [[String: Any]] {
            for entry in limits {
                guard !out.contains(where: { $0.windowKind == .weekly }) else { break }
                guard let scope = entry["scope"] as? [String: Any],
                      let model = scope["model"] as? [String: Any],
                      let displayName = model["display_name"] as? String,
                      let used = usedPercent(entry) else { continue }
                out.append(UsageSnapshot(
                    provider: .claude,
                    timestamp: now,
                    windowKind: .weekly,
                    usedPercent: min(100, max(0, used)),
                    resetAt: resetDate(entry),
                    windowDurationMins: 10080,
                    limitName: displayName,
                    source: source,
                    sourceConfidence: .high
                ))
            }
        }
        return out
    }
}
