import Foundation

/// Live Grok provider. Reads the weekly or monthly credit balance from the
/// grok.com billing endpoint using the token stored by the grok CLI in
/// ~/.grok/auth.json. Optional and OFF by default. Emits a single snapshot;
/// falls back to "unavailable" health when no token or auth file is present.
final class GrokProvider: UsageProvider {
    let provider: Provider = .grok

    private let store: SnapshotStore
    private let readToken: () -> String?
    private let fetchQuota: (String) -> Result<UsageSnapshot, GrokBilling.FetchError>
    private var timer: Timer?
    private var onUpdate: (([UsageSnapshot]) -> Void)?
    private var cached: [UsageSnapshot] = []
    private var generation = UUID()
    private var active = false
    private var fetching = false
    private var schedule = MonthlyQuotaPollSchedule()

    private(set) var health = ProviderHealth(state: .idle, detail: "Not started", lastUpdate: nil, lastError: nil)

    var isAvailable: Bool { readToken() != nil }

    init(store: SnapshotStore,
         readToken: @escaping () -> String? = GrokBilling.token,
         fetchQuota: @escaping (String) -> Result<UsageSnapshot, GrokBilling.FetchError> = GrokBilling.fetch) {
        self.store = store
        self.readToken = readToken
        self.fetchQuota = fetchQuota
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
                    self.health = ProviderHealth(state: .unavailable, detail: "No Grok credential", lastUpdate: nil, lastError: nil)
                    self.onUpdate?([])
                    return
                }
                switch result {
                case .success(let snapshot):
                    self.schedule.succeeded()
                    let now = Date()
                    let prev = self.store.latest(provider: .grok, window: snapshot.windowKind)
                    let changed = prev.map { !$0.sameContent(as: snapshot) } ?? true
                    let stale = prev.map { snapshot.timestamp.timeIntervalSince($0.timestamp) >= 300 } ?? true
                    if changed || stale { self.store.append(snapshot) }
                    self.cached = [snapshot]
                    let detail = snapshot.windowKind == .sevenDay ? "weekly credits" : "monthly credits"
                    self.health = ProviderHealth(state: .connected, detail: detail, lastUpdate: now, lastError: nil)
                    self.onUpdate?([snapshot])
                case .failure(let error):
                    self.schedule.failed()
                    self.health = ProviderHealth(state: .error, detail: "billing fetch failed", lastUpdate: nil, lastError: error.message)
                    self.onUpdate?([])
                }
            }
        }
    }
}

/// Pure helpers for reading the grok token and parsing billing into a snapshot.
/// Kept free of any logging so the token never leaks.
enum GrokBilling {
    /// Carries a redacted, token-free message for the failure case.
    struct FetchError: Error { let message: String }

    static let endpoint = URL(string: "https://cli-chat-proxy.grok.com/v1/billing")!

    /// Read credentials in stable key order; the file has no verified active-account field.
    static func token() -> String? {
        let path = NSString(string: "~/.grok/auth.json").expandingTildeInPath
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return token(from: data)
    }

    static func token(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        for name in json.keys.sorted() {
            if let dict = json[name] as? [String: Any], let key = dict["key"] as? String, !key.isEmpty {
                return key
            }
        }
        return nil
    }

    /// Parse a billing JSON body into a single UsageSnapshot: the credit
    /// percentage for the current period when there is one, else monthly credits.
    /// Exposed for the self-test; returns nil if the shape is unexpected.
    static func snapshot(from body: Data, now: Date = Date()) -> UsageSnapshot? {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let config = json["config"] as? [String: Any] else {
            return nil
        }
        return isCreditsReport(config) ? creditsSnapshot(config, now: now) : monthlySnapshot(config, now: now)
    }

    private static func isCreditsReport(_ config: [String: Any]) -> Bool {
        config["creditUsagePercent"] != nil
            || (config["currentPeriod"] as? [String: Any])?["type"] as? String == "USAGE_PERIOD_TYPE_WEEKLY"
    }

    /// Unified billing accounts have weekly credits and read zero on the monthly fields.
    private static func creditsSnapshot(_ config: [String: Any], now: Date) -> UsageSnapshot? {
        guard let percent = config["creditUsagePercent"] as? Double, percent.isFinite, percent >= 0,
              let period = config["currentPeriod"] as? [String: Any],
              let start = (period["start"] as? String).flatMap(JSONLines.parseDate),
              let end = (period["end"] as? String).flatMap(JSONLines.parseDate) else {
            return nil
        }
        let durationMins = end.timeIntervalSince(start) / 60
        let window = WindowKind.classify(durationMins: durationMins)
        guard window == .sevenDay || window == .monthly else { return nil }
        return UsageSnapshot(
            provider: .grok,
            timestamp: now,
            windowKind: window,
            usedPercent: min(percent, 100),
            resetAt: end,
            windowDurationMins: durationMins,
            limitName: window == .sevenDay ? "Weekly credits" : "Monthly credits",
            source: "grok.billing",
            sourceConfidence: .high
        )
    }

    private static func monthlySnapshot(_ config: [String: Any], now: Date) -> UsageSnapshot? {
        guard let limit = (config["monthlyLimit"] as? [String: Any])?["val"] as? Double,
              limit >= 0,
              let used = (config["used"] as? [String: Any])?["val"] as? Double else {
            return nil
        }
        // A zero limit is a real state (no included credits this cycle), not a
        // bad body: anything used against it means the allowance is exhausted.
        let usedPercent = limit > 0 ? used / limit * 100 : 100

        let end = (config["billingPeriodEnd"] as? String).flatMap(JSONLines.parseDate)
        let start = (config["billingPeriodStart"] as? String).flatMap(JSONLines.parseDate)
        var durationMins: Double?
        if let start, let end { durationMins = end.timeIntervalSince(start) / 60 }

        return UsageSnapshot(
            provider: .grok,
            timestamp: now,
            windowKind: .monthly,
            usedPercent: usedPercent,
            resetAt: end,
            windowDurationMins: durationMins,
            limitName: "Monthly credits",
            source: "grok.billing",
            sourceConfidence: .high
        )
    }

    /// Synchronous fetch (called off the main thread). Never logs the token.
    /// The credits view is asked first; the plain view only when it answered
    /// without a usable reading, so an outage cannot look like an empty month.
    static func fetch(token: String) -> Result<UsageSnapshot, FetchError> {
        let credits = URL(string: endpoint.absoluteString + "?format=credits")!
        switch body(from: credits, token: token) {
        case .failure(let error):
            return .failure(error)
        case .success(let data):
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let config = json["config"] as? [String: Any], isCreditsReport(config) {
                guard let snapshot = creditsSnapshot(config, now: Date()) else {
                    return .failure(FetchError(message: "incomplete credit report"))
                }
                return .success(snapshot)
            }
        }

        return body(from: endpoint, token: token).flatMap { data in
            guard let snap = snapshot(from: data) else {
                return .failure(FetchError(message: "unexpected billing response"))
            }
            return .success(snap)
        }
    }

    private static func body(from url: URL, token: String) -> Result<Data, FetchError> {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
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
            // The stored token expires; only the grok CLI can mint a new one.
            // Say that, rather than leaving the user with a bare status code.
            if status == 401 {
                return .failure(FetchError(message: "Grok sign-in expired — run `grok` in a terminal to sign in again"))
            }
            return .failure(FetchError(message: "HTTP \(status)"))
        }
        return .success(outData)
    }
}
