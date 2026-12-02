import Foundation
import CryptoKit

/// Identity from the profile authenticated by the exact credential used for quota.
/// Local CLI metadata and Keychain item names are not authoritative account IDs.
enum ClaudeAccountIdentity {
    static func request(accessToken: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/profile")!, timeoutInterval: 5)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        return request
    }

    struct Profile {
        let key: String
        let organizationType: String?
        let rateLimitTier: String?
    }

    /// Owned by the serial OAuth fetch queue. Refresh plan metadata even when
    /// Claude Code keeps using the same token across a plan change.
    struct Cache {
        private var entry: (fingerprint: Data, profile: Profile?, attemptedAt: Date)?
        mutating func resolve(token: String, now: Date, fetch: (URLRequest) -> Data?) -> Profile? {
            let fingerprint = Data(SHA256.hash(data: Data(token.utf8)))
            let previous = entry.flatMap { $0.fingerprint == fingerprint ? $0 : nil }
            if let previous, now.timeIntervalSince(previous.attemptedAt) < 300 { return previous.profile }
            let refreshed = fetch(ClaudeAccountIdentity.request(accessToken: token)).flatMap(ClaudeAccountIdentity.profile)
            // A transient profile failure does not change the identity of the
            // same token, but the previous response can no longer attest plan.
            let result = refreshed ?? previous?.profile.map {
                Profile(key: $0.key, organizationType: nil, rateLimitTier: nil)
            }
            entry = (fingerprint, result, now)
            return result
        }
    }

    static func key(profileData: Data) -> String? { profile(profileData)?.key }

    private static func profile(_ data: Data) -> Profile? {
        guard let profile = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let account = profile["account"] as? [String: Any],
              let organization = profile["organization"] as? [String: Any],
              let accountID = account["uuid"] as? String, UUID(uuidString: accountID) != nil,
              let organizationID = organization["uuid"] as? String, UUID(uuidString: organizationID) != nil else { return nil }
        let input = "claude-profile:" + accountID.lowercased() + ":" + organizationID.lowercased()
        let key = SHA256.hash(data: Data(input.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return Profile(key: key, organizationType: organization["organization_type"] as? String,
                       rateLimitTier: organization["rate_limit_tier"] as? String)
    }
}
