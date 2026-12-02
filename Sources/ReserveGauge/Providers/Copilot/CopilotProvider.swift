import Foundation

/// Live GitHub Copilot provider. Reads the monthly premium-request quota from
/// the copilot_internal/user endpoint using an OAuth token from either the
/// Copilot CLI/editor plugins (~/.config/github-copilot/{apps,hosts}.json) or
/// the GitHub CLI (`gh auth token`). Optional and OFF by default. Emits a
/// single monthly snapshot; falls back to "unavailable" health when no token is
/// present, and stays idle when the plan has no premium quota to gauge
/// (unlimited, or token-based billing with no monthly allowance).
final class CopilotProvider: UsageProvider {
    let provider: Provider = .copilot

    private let store: SnapshotStore
    private let readToken: () -> String?
    private let fetchQuota: (String) -> Result<CopilotQuota.Quota, CopilotQuota.FetchError>
    private var timer: Timer?
    private var onUpdate: (([UsageSnapshot]) -> Void)?
    private var cached: [UsageSnapshot] = []
    private var generation = UUID()
    private var active = false
    private var fetching = false
    private var schedule = MonthlyQuotaPollSchedule()
    private let quotaStateStore: CopilotQuotaStateStore
    private(set) var unavailableQuotaReason: String?

    private(set) var health = ProviderHealth(state: .idle, detail: "Not started", lastUpdate: nil, lastError: nil)

    var isAvailable: Bool { readToken() != nil }

    init(store: SnapshotStore,
         readToken: @escaping () -> String? = CopilotQuota.token,
         fetchQuota: @escaping (String) -> Result<CopilotQuota.Quota, CopilotQuota.FetchError> = CopilotQuota.fetch,
         quotaStateStore: CopilotQuotaStateStore = CopilotQuotaStateStore()) {
        self.store = store
        self.readToken = readToken
        self.fetchQuota = fetchQuota
        self.quotaStateStore = quotaStateStore
        self.unavailableQuotaReason = quotaStateStore.load()?.unavailableReason
    }

    func currentSnapshots() -> [UsageSnapshot] { cached }

    func start(onUpdate: @escaping ([UsageSnapshot]) -> Void) {
        self.onUpdate = onUpdate
        guard !active else { refreshAvailability(); return }
        active = true
        fetch()
        // Probe missing credentials each minute; schedule network polls separately.
        let t = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.poll()
        }
        t.tolerance = 10
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func poll(now: Date = Date()) {
        if health.state == .unavailable || schedule.isDue(at: now) {
            fetch(now: now)
        }
    }

    func refreshAfterHistoryReset() {
        guard active else { return }
        cached.removeAll()
        health = ProviderHealth(state: .idle, detail: "Checking current quota", lastUpdate: nil, lastError: nil)
        // Requests started before deletion must not repopulate the cleared store.
        generation = UUID()
        fetching = false
        fetch()
    }

    func refreshAvailability() {
        guard health.state == .unavailable || health.state == .error else { return }
        fetch()
    }

    func stop() {
        active = false
        generation = UUID()
        timer?.invalidate(); timer = nil
        fetching = false
        schedule = MonthlyQuotaPollSchedule()
        onUpdate = nil
    }

    /// Credentials and transport run off-main; stopped/replaced generations
    /// cannot publish a late response or modify persisted quota/history state.
    private func fetch(now: Date = Date()) {
        guard active, !fetching else { return }
        fetching = true
        schedule.attempted(at: now)
        let requestGeneration = generation
        let readToken = self.readToken
        let fetchQuota = self.fetchQuota
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = readToken().map { fetchQuota($0) }
            DispatchQueue.main.async {
                guard let self, self.active, self.generation == requestGeneration else { return }
                self.fetching = false
                guard let result else {
                    self.schedule.succeeded()
                    self.health = ProviderHealth(state: .unavailable, detail: "No Copilot credential", lastUpdate: nil, lastError: nil)
                    self.onUpdate?([])
                    return
                }
                switch result {
                case .success(.gauge(let snapshot)):
                    self.schedule.succeeded()
                    let now = Date()
                    let prev = self.store.latest(provider: .copilot, window: .monthly)
                    let changed = prev.map { !$0.sameContent(as: snapshot) } ?? true
                    let stale = prev.map { snapshot.timestamp.timeIntervalSince($0.timestamp) >= 300 } ?? true
                    if changed || stale { self.store.append(snapshot) }
                    self.unavailableQuotaReason = nil
                    self.quotaStateStore.save(.init(observedAt: now, unavailableReason: nil))
                    self.cached = [snapshot]
                    self.health = ProviderHealth(state: .connected, detail: "monthly premium requests", lastUpdate: now, lastError: nil)
                    self.onUpdate?([snapshot])
                case .success(.noGauge(let reason)):
                    self.schedule.succeeded()
                    let now = Date()
                    self.unavailableQuotaReason = reason
                    self.quotaStateStore.save(.init(observedAt: now, unavailableReason: reason))
                    self.cached = []
                    self.health = ProviderHealth(state: .idle, detail: reason, lastUpdate: now, lastError: nil)
                    self.onUpdate?([])
                case .failure(let error):
                    self.schedule.failed()
                    self.health = ProviderHealth(state: .error, detail: "quota fetch failed", lastUpdate: nil, lastError: error.message)
                    self.onUpdate?([])
                }
            }
        }
    }
}

/// Pure helpers for reading the Copilot OAuth token and parsing the premium
/// request quota into a snapshot. Kept free of any logging so the token never
/// leaks.
enum CopilotQuota {
    /// Carries a redacted, token-free message for the failure case.
    struct FetchError: Error { let message: String }

    /// A parsed quota: a real gauge, or "no gauge" (unlimited / no premium
    /// allowance) carrying a short reason for the health detail.
    enum Quota { case gauge(UsageSnapshot); case noGauge(String) }

    static let endpoint = URL(string: "https://api.github.com/copilot_internal/user")!

    /// Prefer the GitHub CLI's explicitly selected github.com account. Stale
    /// editor credentials must not hide that account. Never switch credentials
    /// in response to an HTTP failure, which could silently change accounts.
    static func token() -> String? {
        token(cliToken: ghCliToken, fileToken: copilotFileToken)
    }

    static func token(cliToken: () -> String?, fileToken: () -> String?) -> String? {
        cliToken() ?? fileToken()
    }

    static func fileToken(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        for host in json.keys.sorted() where host == "github.com" || host.hasPrefix("github.com:") {
            if let dict = json[host] as? [String: Any],
               let token = dict["oauth_token"] as? String, !token.isEmpty { return token }
        }
        return nil
    }

    /// Read the github.com OAuth token from the Copilot credential files.
    /// apps.json (newer, keyed "github.com:<clientId>") is tried before
    /// hosts.json (older, keyed "github.com"). Returns the first oauth_token.
    private static func copilotFileToken() -> String? {
        let base = NSString(string: "~/.config/github-copilot").expandingTildeInPath
        for name in ["apps.json", "hosts.json"] {
            let path = (base as NSString).appendingPathComponent(name)
            guard let data = FileManager.default.contents(atPath: path) else { continue }
            if let token = fileToken(from: data) { return token }
        }
        return nil
    }

    /// Ask the GitHub CLI for the stored token (`gh auth token`). gh keeps the
    /// token in the Keychain, so we can't read a file; we run the binary. A GUI
    /// app has a minimal PATH, so gh is located at its common install paths.
    /// The token is captured in-process and never logged.
    private static func ghCliToken() -> String? {
        guard let ghPath = Shell.which("gh"),
              let result = Shell.run(ghPath, ["auth", "token", "--hostname", "github.com"], timeout: 3),
              result.exitCode == 0 else { return nil }
        let token = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    /// Parse the copilot_internal/user body. Returns `.noGauge` when there is no
    /// premium allowance to show (unlimited, or token-based billing with no
    /// monthly quota — where percent_remaining is a meaningless 0), `.gauge` with
    /// a monthly snapshot otherwise, and nil if the shape is unexpected. Exposed
    /// for the self-test.
    static func snapshot(from body: Data, now: Date = Date()) -> Quota? {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let snaps = json["quota_snapshots"] as? [String: Any],
              let premium = snaps["premium_interactions"] as? [String: Any] else {
            return nil
        }
        if premium["unlimited"] as? Bool == true { return .noGauge("premium requests unlimited") }
        // has_quota=false (or a zero entitlement) means the plan has no premium
        // allowance — percent_remaining is 0 but that is NOT "100% used".
        let entitlement = (premium["entitlement"] as? NSNumber)?.doubleValue ?? 0
        let hasQuota = (premium["has_quota"] as? Bool) ?? (entitlement > 0)
        if !hasQuota { return .noGauge("no premium quota (token-based billing)") }
        guard let pctRemaining = (premium["percent_remaining"] as? NSNumber)?.doubleValue else { return nil }

        let usedPercent = max(0, min(100, 100 - pctRemaining))
        let plan = (json["copilot_plan"] as? String).map { $0.capitalized }

        // quota_reset_date is a plain "yyyy-MM-dd" (monthly reset, UTC).
        var resetAt: Date?
        if let dateStr = json["quota_reset_date"] as? String {
            let f = DateFormatter()
            f.calendar = Calendar(identifier: .gregorian)
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(identifier: "UTC")
            f.dateFormat = "yyyy-MM-dd"
            resetAt = f.date(from: dateStr)
        }

        return .gauge(UsageSnapshot(
            provider: .copilot,
            timestamp: now,
            windowKind: .monthly,
            usedPercent: usedPercent,
            resetAt: resetAt,
            windowDurationMins: 30 * 24 * 60,   // ponytail: ~30-day month; refine if forecasts drift
            limitName: "Premium requests",
            planType: plan,
            source: "copilot.user",
            sourceConfidence: .high
        ))
    }

    /// Synchronous fetch (called off the main thread). Never logs the token.
    static func fetch(token: String) -> Result<Quota, FetchError> {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.setValue("token \(token)", forHTTPHeaderField: "Authorization")
        // copilot_internal is gated on a Copilot-client User-Agent.
        request.setValue("GitHubCopilotChat/0.26.7", forHTTPHeaderField: "User-Agent")
        request.setValue("vscode/1.104.1", forHTTPHeaderField: "Editor-Version")
        request.timeoutInterval = 20

        var outData: Data?
        var outError: Error?
        var status = 0
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, response, error in
            outData = data
            outError = error
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
            sem.signal()
        }.resume()
        sem.wait()

        if let outError { return .failure(FetchError(message: outError.localizedDescription)) }
        guard (200..<300).contains(status), let outData else {
            return .failure(FetchError(message: "HTTP \(status)"))
        }
        guard let result = snapshot(from: outData) else {
            return .failure(FetchError(message: "unexpected user response"))
        }
        return .success(result)
    }
}
