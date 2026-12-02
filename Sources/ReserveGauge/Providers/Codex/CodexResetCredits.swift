import Foundation
import CryptoKit

/// Summary of the user's banked Codex rate-limit resets (the "save a reset, use
/// it later" credits OpenAI grants). Shown as one plain line in the Codex card.
struct CodexResetCredits: Equatable {
    var availableCount: Int
    /// One expiry per banked reset, soonest first.
    var expiries: [Date] = []
    var nextExpiry: Date? { expiries.first }
}

/// Fetches banked rate-limit resets from OpenAI's backend using the token the
/// Codex CLI already stores in ~/.codex/auth.json. This is the same undocumented
/// endpoint Codex Desktop itself calls (returns clean JSON, not the Cloudflare
/// HTML page that the /codex/usage path serves). Best-effort: any failure (no
/// token, expired token, network, shape change) just returns nil and the line
/// stays hidden.
struct CodexResetCreditsClient {
    var currentKey: () -> String?
    var fetch: (String) async -> CodexResetCredits?

    static let live = Self(currentKey: { readAuth()?.key }, fetch: fetchForAccount)

    private static let endpoint = URL(string: "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits")!

    private struct Response: Decodable {
        var credits: [Credit]?
        var available_count: Int?
        struct Credit: Decodable {
            var status: String?
            var expires_at: String?
        }
    }

    private static func fetchForAccount(_ key: String) async -> CodexResetCredits? {
        guard let auth = readAuth(), auth.key == key, CodexProcessManager.codexPath() != nil else { return nil }
        var req = URLRequest(url: endpoint)
        req.timeoutInterval = 15
        req.setValue("Bearer \(auth.token)", forHTTPHeaderField: "Authorization")
        req.setValue(auth.account, forHTTPHeaderField: "ChatGPT-Account-ID")
        req.setValue("codex-1", forHTTPHeaderField: "OpenAI-Beta")
        req.setValue("Codex Desktop", forHTTPHeaderField: "originator")

        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let decoded = try? JSONDecoder().decode(Response.self, from: data)
        else { return nil }

        let available = (decoded.credits ?? []).filter { ($0.status ?? "") == "available" }
        let expiries = available.compactMap { $0.expires_at.flatMap(parseDate) }.sorted()
        let count = decoded.available_count ?? available.count
        return CodexResetCredits(availableCount: count, expiries: expiries)
    }

    private static func readAuth() -> (token: String, account: String, key: String)? {
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".codex/auth.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = obj["tokens"] as? [String: Any],
              let token = tokens["access_token"] as? String, !token.isEmpty
        else { return nil }
        let account = (tokens["account_id"] as? String) ?? ""
        // Older credentials may omit account_id. Bind their cache to this token
        // without retaining the bearer token or writing an identifier to disk.
        let key = account.isEmpty ? "token:" + Data(SHA256.hash(data: Data(token.utf8))).base64EncodedString()
                                  : "account:" + account
        return (token, account, key)
    }

    /// Parse "2026-07-12T02:09:32.344458Z" — drop fractional seconds (the count of
    /// digits varies) and read UTC. We only ever show the calendar day.
    private static func parseDate(_ s: String) -> Date? {
        var trimmed = s
        if let dot = s.firstIndex(of: "."), s.hasSuffix("Z") {
            trimmed = String(s[..<dot]) + "Z"
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return f.date(from: trimmed)
    }
}

/// The currently signed-in Codex account, read from ~/.codex/auth.json. Keyed by
/// the stable account_id; the email (from the access-token JWT) is the label.
enum CodexAccount {
    static func current() -> (key: String, label: String)? {
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".codex/auth.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = obj["tokens"] as? [String: Any] else { return nil }
        let accountId = tokens["account_id"] as? String
        var email: String?
        if let access = tokens["access_token"] as? String, let claims = JWT.claims(access) {
            email = (claims["email"] as? String)
                ?? (claims["https://api.openai.com/profile"] as? [String: Any])?["email"] as? String
        }
        guard let key = (accountId ?? email), !key.isEmpty else { return nil }
        return (key, email ?? "Codex account")
    }
}
