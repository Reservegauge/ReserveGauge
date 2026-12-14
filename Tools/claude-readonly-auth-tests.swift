
// Synthetic adapters only: this executable cannot read a real credential.
enum Shell {
    struct Result { let stdout: String; let exitCode: Int32 }
    static var credential = ""
    static var reads = 0
    static func run(_ path: String, _ args: [String], timeout: TimeInterval) -> Result? {
        precondition(path == "/usr/bin/security")
        let sharedService = ["find-generic-password", "-s", "Claude Code-credentials"]
        // Reproduce Keychain matching the MCP-only item when queried by service alone.
        if args == sharedService + ["-w"] {
            reads += 1
            return Result(stdout: #"{"mcpOAuth":{}}"#, exitCode: 0)
        }
        precondition(args == sharedService + ["-a", NSUserName(), "-w"])
        precondition(timeout == 5)
        reads += 1
        return Result(stdout: credential, exitCode: 0)
    }
}
final class AppLogger { static let shared = AppLogger(); func info(_ message: String) {} }
enum ClaudeEstimator { static func scopeStart(forVerifiedKey: String, now: Date) -> Date { now } }

extension ClaudeOAuthUsage {
    static func fixtureFetch(now: Date, transport: @escaping (URLRequest) -> (Data?, HTTPURLResponse?, Error?)) async -> ([UsageSnapshot], Status?) {
        await withCheckedContinuation { continuation in
            fetch(loadCredential: readCredential, transport: transport, now: { now }) { snapshots in
                continuation.resume(returning: (snapshots, lastStatus))
            }
        }
    }
}

@main struct ReadOnlyAuthTests {
    static func main() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func credential(_ token: String, expires: TimeInterval) -> String {
            String(data: try! JSONSerialization.data(withJSONObject: ["claudeAiOauth": ["accessToken": token, "refreshToken": "synthetic-refresh-never-consumed", "expiresAt": expires * 1000]]), encoding: .utf8)!
        }
        var requests: [URLRequest] = []
        let transport: (URLRequest) -> (Data?, HTTPURLResponse?, Error?) = { request in
            requests.append(request)
            precondition(request.httpMethod == "GET" && request.httpBody == nil)
            precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-renewed")
            let path = request.url!.path
            precondition(["/api/oauth/profile", "/api/oauth/usage"].contains(path))
            let json = path.hasSuffix("profile")
                ? #"{"account":{"uuid":"11111111-1111-1111-1111-111111111111"},"organization":{"uuid":"22222222-2222-2222-2222-222222222222"}}"#
                : #"{"five_hour":{"utilization":25,"resets_at":"2027-01-16T12:00:00Z"},"cedar_ember":{"eligible":true,"grants":[{"resets_left":1,"ends_at":"2027-02-01T16:00:00+00:00"},{"resets_left":2,"ends_at":"2027-02-01T09:00:00Z"},{"resets_left":9,"ends_at":"2027-01-01T00:00:00Z"},{"resets_left":0,"ends_at":"2027-02-01T18:00:00Z"}]}}"#
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil), nil)
        }
        for expires in [now.timeIntervalSince1970 - 1, now.timeIntervalSince1970 + 60] {
            Shell.credential = credential("synthetic-expired", expires: expires)
            let (snapshots, status) = await ClaudeOAuthUsage.fixtureFetch(now: now, transport: transport)
            precondition(snapshots.isEmpty && status == .tokenExpired)
            precondition(requests.isEmpty, "Expired owner credentials must never trigger token exchange")
        }
        Shell.credential = credential("synthetic-renewed", expires: now.timeIntervalSince1970 + 3600)
        let (snapshots, status) = await ClaudeOAuthUsage.fixtureFetch(now: now, transport: transport)
        precondition(status == .ok(windows: 1) && snapshots.count == 1)
        precondition(snapshots[0].usedPercent == 25 && snapshots[0].accountKey != nil)
        let grants = ClaudeOAuthUsage.lastResetGrants
        let iso = ISO8601DateFormatter()
        precondition(grants.map(\.count) == [2, 1] &&
                     grants.map(\.expiresAt) == [iso.date(from: "2027-02-01T09:00:00Z"), iso.date(from: "2027-02-01T16:00:00Z")],
                     "A quota GET must preserve the distinct expiry times of unspent, unexpired grants")
        precondition(requests.count == 2 && Shell.reads == 3, "Next poll must reread the CLI-owned credential")
        Shell.credential = "{}"
        let (missing, missingStatus) = await ClaudeOAuthUsage.fixtureFetch(now: now, transport: transport)
        precondition(missing.isEmpty && missingStatus == .noCredential && requests.count == 2)
        precondition(ClaudeOAuthUsage.lastResetGrants.isEmpty, "A signed-out account must not retain reset grants")
        let weekly = #"{"utilization":25,"resets_at":"2027-01-16T12:00:00Z"}"#
        let active = #"{"utilization":50,"resets_at":"2027-01-15T12:00:00Z"}"#
        func quota(subscription: String, tier: String? = nil, short: String? = nil,
                   liveTier: String? = nil, at date: Date? = nil) async -> [UsageSnapshot] {
            var fields: [String: Any] = ["accessToken": liveTier == nil ? "synthetic-renewed" : "same-profile-token", "expiresAt": (now.timeIntervalSince1970 + 3600) * 1000,
                                        "subscriptionType": subscription]
            fields["rateLimitTier"] = tier
            Shell.credential = String(decoding: try! JSONSerialization.data(withJSONObject: ["claudeAiOauth":fields]), as: UTF8.self)
            let (snapshots, _) = await ClaudeOAuthUsage.fixtureFetch(now: date ?? now) { req in
                if req.url!.path.hasSuffix("profile"), let liveTier {
                    let profile = """
                        {"account":{"uuid":"11111111-1111-1111-1111-111111111111"},
                         "organization":{"uuid":"22222222-2222-2222-2222-222222222222",
                            "organization_type":"claude_max","rate_limit_tier":"\(liveTier)"}}
                        """
                    return (Data(profile.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil), nil)
                }
                let extra = short.map { ",\"five_hour\":\($0)" } ?? ""
                let json = "{\"seven_day\":\(weekly)\(extra)}"
                return (Data(json.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil), nil)
            }
            return snapshots
        }
        let ultra = await quota(subscription: "Ultra")
        precondition(ultra.first?.planType == "ultra" && ultra.first?.claudeFiveHourLimitAbsent == true)
        let tierUltra = await quota(subscription: "max", tier: "default_claude_ultra", short: "null")
        precondition(tierUltra.first?.claudeFiveHourLimitAbsent == true)
        let pendingUltra = await quota(subscription: "ultra", short: active)
        precondition(pendingUltra.contains { $0.windowKind == .fiveHour } && pendingUltra.allSatisfy { $0.claudeFiveHourLimitAbsent != true })
        let malformed = await quota(subscription: "ultra", short: "{}")
        precondition(malformed.first?.claudeFiveHourLimitAbsent != true)
        let max = await quota(subscription: "max", tier: "default_claude_max_10x")
        precondition(max.first?.planType != "ultra" && max.first?.claudeFiveHourLimitAbsent != true)
        let movedToUltra = await quota(subscription: "max", tier: "default_claude_max_5x",
                                      liveTier: "default_claude_max_20x")
        precondition(movedToUltra.first?.planType == "ultra" && movedToUltra.first?.claudeFiveHourLimitAbsent == true)
        let temporary = await quota(subscription: "max", short: active, liveTier: "default_claude_max_20x")
        precondition(temporary.contains { $0.windowKind == .fiveHour } && temporary.allSatisfy { $0.claudeFiveHourLimitAbsent != true })
        let downgraded = await quota(subscription: "ultra", liveTier: "default_claude_max_5x", at: now.addingTimeInterval(301))
        precondition(downgraded.first?.planType != "ultra" && downgraded.first?.claudeFiveHourLimitAbsent != true)
        print("PASS: authenticated legacy Max 20× tier overrides stale CLI label, preserves temporary caps, and refreshes after same-token downgrade")
        print("PASS: Ultra weekly-only evidence, explicit tier, temporary cap, malformed response and Max isolation")
        print("PASS: expired and near-expiry credentials perform no exchange/write; owner renewal resumes authenticated quota reads; malformed credential stays offline")
    }
}
