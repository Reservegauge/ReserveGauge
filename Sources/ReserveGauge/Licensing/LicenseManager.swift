import Foundation
import CryptoKit
import Combine

/// Legacy purchase validation. Current features remain free.
///
/// Two key types are accepted:
///  1. Lemon Squeezy keys — activated/validated against LS's API (online, no
///     server needed; results cached with an offline grace period).
///  2. Offline Ed25519-signed keys — verified locally against an embedded public
///     key (work fully offline; used for manual sales, comps, refunds).
///
/// Licences are perpetual (no expiry).
@MainActor
final class LicenseManager: ObservableObject {
    static let shared = LicenseManager()

    enum Status: Equatable {
        case licensed(email: String)
        case trial(daysRemaining: Int)
        case expired
    }

    @Published private(set) var status: Status = .trial(daysRemaining: 14)
    @Published private(set) var busy = false

    /// Legacy checkout retained for purchase-record compatibility.
    static let purchaseURL = URL(string: "https://reservegauge.lemonsqueezy.com/checkout/buy/8848b86d-de34-4c84-accb-a04691381358")!

    private let trialDays = 14
    private let graceDays = 14                 // stay licensed offline this long since last validation
    nonisolated private static let publicKeyB64 = "xMy/al/pxLDyjTa5azzQGAuyOEcFcDUsREj4cVlQ5LQ="
    nonisolated private static let lemonSqueezyStoreID = 403_607
    nonisolated private static let lemonSqueezyProductID = 1_162_908
    nonisolated private static let lemonSqueezyVariantID = 1_819_552

    private let defaults: UserDefaults
    private let request: ((String, String) async throws -> [String: Any])?
    private let kKey = "reservegauge.license.key"
    private let kInstance = "reservegauge.license.instance"
    private let kEmail = "reservegauge.license.email"
    private let kValidated = "reservegauge.license.validated"
    private let kTrial = "reservegauge.trial.start"
    private var trialFile: URL { LocalFileStore.baseDirectory.appendingPathComponent("trial") }

    init(defaults: UserDefaults = .standard, refreshOnInit: Bool = true,
         request: ((String, String) async throws -> [String: Any])? = nil) {
        self.defaults = defaults
        self.request = request
        if refreshOnInit { refresh() }
    }

    /// Forecasting is free. Legacy licence state is retained so existing keys
    /// and purchase records continue to validate without gating any features.
    var isActive: Bool { true }
    var isLicensed: Bool { if case .licensed = status { return true }; return false }
    func refresh() {
        // Test/capture overrides (never persisted): force a tier for screenshots.
        // `--pro` would otherwise be a free-Pro bypass, so it is ignored in the
        // notarised Developer-ID release and only works in unsigned/dev builds.
        // `--free` only downgrades (harmless), so it stays available for previews.
        if CommandLine.arguments.contains("--free") { status = .expired; return }
        if CommandLine.arguments.contains("--trial-ending-preview"), !Updater.isDeveloperIDSigned {
            status = .trial(daysRemaining: 3); return
        }
        if CommandLine.arguments.contains("--pro"), !Updater.isDeveloperIDSigned {
            status = .licensed(email: "you@example.com"); return
        }
        if let key = defaults.string(forKey: kKey) {
            if let email = Self.verify(key) {                 // offline signed key
                status = .licensed(email: email); return
            }
            if let email = defaults.string(forKey: kEmail) {  // cached Lemon Squeezy key
                status = .licensed(email: email)              // optimistic from cache
                Task { await revalidateLemonSqueezy(key: key) }
                return
            }
        }
        startTrial()
    }

    private func startTrial() {
        let remaining = trialDays - Int(Date().timeIntervalSince(trialStart) / 86_400)
        status = remaining > 0 ? .trial(daysRemaining: remaining) : .expired
    }

    /// Validate + store a key. Offline signed keys verify instantly; otherwise we
    /// try Lemon Squeezy. Returns nil on success, else a user-facing error.
    func activate(_ raw: String, confirmed: Bool = false) async -> String? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return "Enter your licence key." }
        guard confirmed else { return "Confirm activation before sending a licence key." }
        guard !busy else { return "A licence activation is already in progress. Wait for it to finish." }
        if let saved = defaults.string(forKey: kKey) {
            guard saved != key else { return nil } // Do not consume another activation seat.
            return "A different licence is already saved on this Mac. Contact ReserveGauge support before replacing it."
        }

        if let email = Self.verify(key) {                     // offline signed key
            store(key: key, email: email, instance: nil)
            status = .licensed(email: email)
            return nil
        }

        busy = true; defer { busy = false }
        do {
            let result = try await lemonSqueezyActivate(key: key)
            if result.activated, let email = result.email {
                store(key: key, email: email, instance: result.instanceID)
                status = .licensed(email: email)
                return nil
            }
            // LS caps each licence at 2 Macs; make that the clear, actionable message.
            if let e = result.error, e.lowercased().contains("activation limit") {
                return "This licence is already active on 2 Macs. On a Mac you no longer use, open ReserveGauge → Settings → Remove to free a seat, then try again. Need more Macs? Buy another licence at reservegauge.com."
            }
            return Self.friendlyError(result.error)
        } catch {
            return "Couldn’t reach the licence server. Check your connection and try again."
        }
    }

    func deactivate() {
        // Free the Lemon Squeezy activation seat (best-effort) so reinstalling
        // doesn't permanently burn the 2-activation limit. Offline signed keys
        // have no instance id and are simply skipped.
        if let key = defaults.string(forKey: kKey), let instance = defaults.string(forKey: kInstance) {
            Task { _ = try? await postLemonSqueezy(
                path: "deactivate",
                body: "license_key=\(urlEncode(key))&instance_id=\(urlEncode(instance))") }
        }
        [kKey, kInstance, kEmail, kValidated].forEach { defaults.removeObject(forKey: $0) }
        refresh()
    }

    private func store(key: String, email: String, instance: String?) {
        defaults.set(key, forKey: kKey)
        defaults.set(email, forKey: kEmail)
        if let instance { defaults.set(instance, forKey: kInstance) }
        else { defaults.removeObject(forKey: kInstance) }
        defaults.set(Date(), forKey: kValidated)
    }

    // MARK: - Lemon Squeezy API (license_key endpoints need no API secret)

    private struct ActivateResult { var activated: Bool; var email: String?; var instanceID: String?; var error: String? }

    private func lemonSqueezyActivate(key: String) async throws -> ActivateResult {
        let body = "license_key=\(urlEncode(key))&instance_name=\(urlEncode("ReserveGauge Mac"))"
        let json = try await postLemonSqueezy(path: "activate", body: body)
        let activated = json["activated"] as? Bool ?? false
        let isReserveGauge = Self.isReserveGaugeLicence(json)
        let instanceID = (json["instance"] as? [String: Any])?["id"] as? String
        if activated, !isReserveGauge, let instanceID {
            _ = try? await postLemonSqueezy(
                path: "deactivate",
                body: "license_key=\(urlEncode(key))&instance_id=\(urlEncode(instanceID))")
        }
        return ActivateResult(
            activated: activated && isReserveGauge,
            email: (json["meta"] as? [String: Any])?["customer_email"] as? String,
            instanceID: instanceID,
            error: activated && !isReserveGauge
                ? "That licence key is not for ReserveGauge."
                : json["error"] as? String)
    }

    private func revalidateLemonSqueezy(key: String) async {
        var body = "license_key=\(urlEncode(key))"
        if let instance = defaults.string(forKey: kInstance) { body += "&instance_id=\(urlEncode(instance))" }
        do {
            let json = try await postLemonSqueezy(path: "validate", body: body)
            if json["valid"] as? Bool == true, Self.isReserveGaugeLicence(json) {
                defaults.set(Date(), forKey: kValidated)        // refresh grace window
            } else {
                status = .expired                               // reachable but revoked/refunded
            }
        } catch {
            // Offline: keep the licence valid until the grace window lapses.
            let last = defaults.object(forKey: kValidated) as? Date ?? .distantPast
            if Date().timeIntervalSince(last) > Double(graceDays) * 86_400 { status = .expired }
        }
    }

    private func postLemonSqueezy(path: String, body: String) async throws -> [String: Any] {
        if let request { return try await request(path, body) }
        var req = URLRequest(url: URL(string: "https://api.lemonsqueezy.com/v1/licenses/\(path)")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = body.data(using: .utf8)
        req.timeoutInterval = 12
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return try Self.lemonSqueezyResponse(data: data, statusCode: http.statusCode)
    }

    nonisolated static func lemonSqueezyResponse(data: Data, statusCode: Int) throws -> [String: Any] {
        // Lemon Squeezy returns useful JSON errors for invalid requests. Server
        // failures still throw so revalidation retains its offline grace period.
        guard (200..<300).contains(statusCode)
                || ((400..<500).contains(statusCode) && statusCode != 408 && statusCode != 429) else {
            throw URLError(.badServerResponse)
        }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw URLError(.cannotParseResponse)
        }
        return json
    }

    /// Lemon Squeezy's error strings are developer-facing: a customer who mistypes
    /// a key would otherwise be told "license_key not found.". Map the ones a real
    /// buyer can actually hit onto something that says what to do next.
    nonisolated static func friendlyError(_ raw: String?) -> String {
        let fallback = "That licence key isn’t valid. Paste it straight from your purchase email, including any dashes."
        guard let raw = raw?.lowercased(), !raw.isEmpty else { return fallback }
        if raw.contains("not found") {
            return "We couldn’t find that licence key. Check for a typo, or paste it straight from your purchase email."
        }
        if raw.contains("disabled") || raw.contains("revoked") || raw.contains("refund") {
            return "That licence key is no longer active. If that looks wrong, reply to your purchase receipt and we’ll sort it out."
        }
        if raw.contains("inactive") || raw.contains("pending") {
            return "That licence key isn’t active yet. If you have just bought it, give it a minute and try again."
        }
        return fallback
    }

    nonisolated static func isReserveGaugeLicence(_ json: [String: Any]) -> Bool {
        guard let meta = json["meta"] as? [String: Any] else { return false }
        return meta["store_id"] as? Int == lemonSqueezyStoreID
            && meta["product_id"] as? Int == lemonSqueezyProductID
            && meta["variant_id"] as? Int == lemonSqueezyVariantID
    }

    private func urlEncode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s
    }

    // MARK: - Trial start (earliest of prefs / file, persisted to both)

    private var trialStart: Date {
        let fromDefaults = defaults.object(forKey: kTrial) as? Date
        let fromFile = (try? Data(contentsOf: trialFile)).flatMap { TimeInterval(String(decoding: $0, as: UTF8.self)) }
            .map { Date(timeIntervalSince1970: $0) }
        if let earliest = [fromDefaults, fromFile].compactMap({ $0 }).min() {
            persistTrial(earliest); return earliest
        }
        let now = Date(); persistTrial(now); return now
    }

    private func persistTrial(_ date: Date) {
        defaults.set(date, forKey: kTrial)
        LocalFileStore.ensureDirectories()
        try? Data(String(date.timeIntervalSince1970).utf8).write(to: trialFile, options: .atomic)
    }

    // MARK: - Offline signed keys (Ed25519)

    /// Key format: "RG-" + base64url(payloadJSON) + "." + base64url(signature).
    /// Pure crypto — safe off the main actor (used by CLI diagnostics too).
    nonisolated static func verify(_ key: String) -> String? {
        let cleaned = key.hasPrefix("RG-") ? String(key.dropFirst(3)) : key
        let parts = cleaned.split(separator: ".")
        guard parts.count == 2,
              let payload = b64urlDecode(String(parts[0])),
              let sig = b64urlDecode(String(parts[1])),
              let pubData = Data(base64Encoded: publicKeyB64),
              let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: pubData),
              pub.isValidSignature(sig, for: payload),
              let info = try? JSONDecoder().decode(Payload.self, from: payload)
        else { return nil }
        if let exp = info.expires, exp < Date().timeIntervalSince1970 { return nil }
        return info.email
    }

    private struct Payload: Codable {
        var email: String
        var plan: String?
        var issued: Double?
        var expires: Double?   // epoch seconds; nil = perpetual licence
    }

    nonisolated private static func b64urlDecode(_ s: String) -> Data? {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        return Data(base64Encoded: b)
    }
}
