import SwiftUI
import Combine
import AppKit

/// Central observable state: owns storage, providers, settings and the derived
/// forecasts the UI renders. Lives on the main actor.
@MainActor
final class AppState: ObservableObject {

    // Persisted settings. Saved debounced + off-main so rapid changes (e.g.
    // tapping through the basis picker) never block the UI on disk I/O.
    @Published var settings: AppSettings {
        didSet {
            scheduleSettingsSave()
            if oldValue.showAntigravityUsage != settings.showAntigravityUsage
                || oldValue.demoMode != settings.demoMode {
                if settings.showAntigravityUsage && !settings.demoMode {
                    refreshAntigravityUsage(force: true)
                } else {
                    antigravityGeneration = UUID()
                    antigravityTask?.cancel()
                    antigravityTask = nil
                    antigravityReading = AntigravityReading()
                    antigravityCheckedAt = nil
                    providerHealth.removeValue(forKey: .antigravity)
                    if oldValue.showAntigravityUsage != settings.showAntigravityUsage {
                        refresh()
                    }
                }
            } else if oldValue.showAntigravityPartnerModels != settings.showAntigravityPartnerModels
                        && settings.showAntigravityUsage {
                refresh()
            }
            if oldValue.demoMode != settings.demoMode
                || oldValue.enabledProviders.contains(.codex) != settings.enabledProviders.contains(.codex) {
                refreshCodexResetCredits()
            }
        }
    }

    private struct AntigravityReading: Equatable {
        var usage: AntigravityUsage = .loading
        var fetchedAt: Date?
    }

    @Published private var antigravityReading = AntigravityReading()
    var antigravityUsage: AntigravityUsage {
        if settings.demoMode && settings.enabledProviders.contains(.antigravity) {
            let fiveKey = AntigravityUsage.BucketKey(groupName: "Gemini Models", window: .fiveHour)
            let weekKey = AntigravityUsage.BucketKey(groupName: "Gemini Models", window: .weekly)
            var five = snapshotIndex.antigravityLatestByKey[fiveKey]
            var week = snapshotIndex.antigravityLatestByKey[weekKey]
            if five == nil && week == nil {
                for s in DemoProvider.history(for: .antigravity, now: Date()) {
                    if s.windowKind == .fiveHour { five = s }
                    else if s.windowKind == .weekly || s.windowKind == .sevenDay { week = s }
                }
            }
            let buckets: [AntigravityUsage.Bucket] = [
                five.map { AntigravityUsage.Bucket(window: .fiveHour, remaining: max(0, min(1, $0.remainingPercent / 100)), reset: $0.resetAt) },
                week.map { AntigravityUsage.Bucket(window: .weekly, remaining: max(0, min(1, $0.remainingPercent / 100)), reset: $0.resetAt) }
            ].compactMap { $0 }
            if !buckets.isEmpty {
                return .current([AntigravityUsage.Group(name: "Gemini Models", buckets: buckets)])
            }
        }
        return antigravityReading.usage
    }
    var antigravityDashboardUsage: AntigravityUsage {
        antigravityUsage.forDashboard(showPartnerModels: settings.showAntigravityPartnerModels)
    }
    var hasAntigravityReader: Bool { antigravityReader != nil }
    private var liveAntigravityBuckets: Set<AntigravityUsage.BucketKey>? {
        guard !settings.demoMode, hasAntigravityReader else { return nil }
        guard case .current(let groups) = antigravityUsage else { return [] }
        return Set(groups.flatMap { group in
            group.buckets.map { AntigravityUsage.BucketKey(groupName: group.name, window: $0.window) }
        })
    }
    private var liveAntigravityGroupKeys: Set<String>? {
        liveAntigravityBuckets.map { Set($0.compactMap(\.groupKey)) }
    }
    var hiddenAntigravityPartnerNotice: String? {
        guard !settings.showAntigravityPartnerModels,
              case .current(let groups) = antigravityUsage else { return nil }
        let now = Date()
        var worstSeverity = 0
        for group in groups where AntigravityUsage.isPartnerGroupName(group.name) {
            for bucket in group.buckets where bucket.isCurrent(at: now) {
                if bucket.remaining == 0 {
                    worstSeverity = max(worstSeverity, ForecastStatus.limited.severity)
                } else if let forecast = antigravityForecast(groupName: group.name, window: bucket.window),
                          forecast.status != .noData,
                          forecast.status == .limited || forecast.projectedCurve != nil || forecast.burnRatePercentPerHour != nil {
                    worstSeverity = max(worstSeverity, forecast.status.severity)
                }
            }
        }
        if worstSeverity >= ForecastStatus.limited.severity {
            return "Claude & GPT models at limit (hidden in Settings)"
        }
        if worstSeverity >= ForecastStatus.risky.severity {
            return "Claude & GPT models at risk (hidden in Settings)"
        }
        return nil
    }

    @Published private(set) var antigravityGroupForecasts: [AntigravityUsage.BucketKey: ForecastResult] = [:]
    @Published private(set) var antigravityGroupPaces: [String?: PaceResult] = [:]
    @Published private(set) var antigravityGroupCalibrated: [String?: CalibratedProjection] = [:]
    private let antigravityReader: (@Sendable () -> AntigravityUsage)?
    private var antigravityTask: Task<Void, Never>?
    private var antigravityGeneration = UUID()
    private var antigravityCheckedAt: Date?

    // Derived, recomputed on refresh.
    @Published private(set) var claudeCurrent: ClaudeEstimator.CurrentSettings?
    @Published private(set) var workingSnapshots: [UsageSnapshot] = []
    @Published private(set) var forecasts: [String: ForecastResult] = [:]
    @Published private(set) var paces: [Provider: PaceResult] = [:]
    @Published private(set) var recommendations: [Recommendation] = []
    @Published private(set) var lastRefresh: Date?
    @Published private(set) var providerHealth: [Provider: ProviderHealth] = [:]
    /// Credential presence per provider (+ how to connect). Refreshed off-main
    /// when onboarding or Settings appear.
    @Published private(set) var providerConnections: [Provider: ProviderConnection] = [:]
    @Published private(set) var calibrated: [Provider: CalibratedProjection] = [:]
    /// Banked Codex rate-limit resets (count + soonest expiry), or nil when none
    /// / Codex disabled / unreadable. Refreshed slowly (they change rarely).
    @Published private var liveResetCredits: CodexResetCredits?
    var codexResetCredits: CodexResetCredits? {
        guard settings.enabledProviders.contains(.codex) else { return nil }
        if settings.demoMode {
            return CodexResetCredits(availableCount: 2, expiries: [18, 25].compactMap {
                Calendar.current.date(byAdding: .day, value: $0, to: Date())
            })
        }
        return liveResetCredits
    }
    /// Other accounts seen earlier (different from the one signed in now), with
    /// their last-known reset windows so you can watch when they free up.
    @Published private(set) var otherAccounts: [RememberedAccount] = []

    /// Tracks Claude/Codex working state for the menu-bar orb. Only watches when
    /// the feature is enabled.
    @Published private(set) var activityHookError: String?
    let activityMonitor = ActivityMonitor()

    let usageHistory: UsageHistory
    private let snapshotStore = SnapshotStore()
    private let settingsStore = SettingsStore()
    private let accountRegistry = AccountRegistry()
    private let quotaStateStore: CopilotQuotaStateStore
    @Published private(set) var quotaUnavailableReasons: [Provider: String] = [:]
    private var providerGenerations: [Provider: UUID] = [:]
    private var liveProviders: [Provider: UsageProvider] = [:]
    private var refreshTimer: Timer?

    private var historyTimer: Timer?

    private var pruneTimer: Timer?

    private let resetCreditsClient: CodexResetCreditsClient?
    private var resetCreditsAccount: String?
    private var resetCreditsTask: Task<Void, Never>?
    private var resetCreditsCheckedAt: Date?
    private var resetCreditsRetryAfter: Date?
    private let firstLocalReadKey = "reservegauge.metrics.first-local-read"
    private let providerFoundKey = "reservegauge.metrics.provider-found"
    private let trialOfferShownKey = "reservegauge.metrics.trial-offer-shown"
    private let checkoutOpenedKey = "reservegauge.metrics.checkout-opened"
    private var pingsInFlight: Set<String> = []
    private let guideAttributionKey = "reservegauge.metrics.guide-attribution"
    private var downloadAttribution: GuideDownloadAttribution?

    /// Keep one computation and one pending refresh, not a backlog per provider
    /// callback. Only the latest request may publish or trigger notifications.
    private let computeQueue: DispatchQueue
    private var refreshRunning = false
    private var refreshPending = false
    /// Allows offline state/forecast verification without timers, credentials,
    /// notifications, provider processes or persisted settings changes.
    private let accountIdentityProvider: ((Provider) -> (key: String, label: String)?)?
    private let servicesEnabled: Bool
    private let providerFactory: (Provider, SnapshotStore) -> UsageProvider
    private let metricsDefaults: UserDefaults
    private let metricsReporter: (String, @escaping (Bool) -> Void) -> Void

    fileprivate struct SeriesKey: Hashable {
        let provider: Provider
        let windowKind: WindowKind
    }

    /// Pre-grouped, pre-indexed view of `workingSnapshots` built once off-main
    /// and reused across unchanged refreshes so `@MainActor` UI accessors
    /// (`availableSeries`, `series`, `latestSnapshot`, `freshnessLabel`) run in O(1).
    fileprivate struct SnapshotIndex {
        var seriesByKey: [SeriesKey: [UsageSnapshot]] = [:]
        var windowsByProvider: [Provider: [WindowKind]] = [:]
        var allAvailableSeries: [(Provider, WindowKind)] = []
        var latestBySeries: [SeriesKey: UsageSnapshot] = [:]
        var latestByProvider: [Provider: UsageSnapshot] = [:]
        var antigravitySeriesByKey: [AntigravityUsage.BucketKey: [UsageSnapshot]] = [:]
        var antigravityLatestByKey: [AntigravityUsage.BucketKey: UsageSnapshot] = [:]
        var antigravityGroupNames: [String: String] = [:]
        var antigravityGroupOrder: [String?] = []
        var antigravityWindowsByGroup: [String?: [WindowKind]] = [:]
        var latestClaudeLive: UsageSnapshot?
        var hasClaudeSnapshot: Bool = false
    }

    fileprivate struct SnapshotComputeCache {
        var storeVersion: UInt64
        var enabledProviders: Set<Provider>
        var accountKeys: [Provider: String]
        var claudeScopeSince: Date?
        var hasFutureSnapshots: Bool
        var hideShort: Bool
        var snapshots: [UsageSnapshot]
        var index: SnapshotIndex
    }
    private var snapshotComputeCache: SnapshotComputeCache?
    private var snapshotIndex = SnapshotIndex()

    /// The result of one off-main forecast computation.
    struct ForecastBundle {
        var snapshots: [UsageSnapshot]
        fileprivate var index: SnapshotIndex
        fileprivate var computeCache: SnapshotComputeCache?
        var observations: [String: UsageSnapshot]
        var forecasts: [String: ForecastResult]
        var paces: [Provider: PaceResult]
        var calibrated: [Provider: CalibratedProjection]
        var antigravityGroupForecasts: [AntigravityUsage.BucketKey: ForecastResult]
        var antigravityGroupObservations: [AntigravityUsage.BucketKey: UsageSnapshot]
        var antigravityGroupPaces: [String?: PaceResult]
        var antigravityGroupCalibrated: [String?: CalibratedProjection]
        var recommendations: [Recommendation]
        var claudeCurrent: ClaudeEstimator.CurrentSettings?
        var quotaUnavailableReasons: [Provider: String]
    }

    init(startServices: Bool = true,
         metricsDefaults: UserDefaults = .standard,
         computeQueue: DispatchQueue = DispatchQueue(label: "reservegauge.forecast", qos: .userInitiated),
         usageHistory: UsageHistory = UsageHistory(),
         providerFactory: ((Provider, SnapshotStore) -> UsageProvider)? = nil,
         metricsReporter: ((String, @escaping (Bool) -> Void) -> Void)? = nil,
         downloadAttribution: GuideDownloadAttribution? = GuideDownloadAttribution(metadata: Bundle.main.infoDictionary ?? [:]),
         quotaStateStore: CopilotQuotaStateStore = CopilotQuotaStateStore(),
         resetCreditsClient: CodexResetCreditsClient? = nil,
         accountIdentityProvider: ((Provider) -> (key: String, label: String)?)? = nil,
         antigravityReader: (@Sendable () -> AntigravityUsage)? = nil) {
        self.metricsDefaults = metricsDefaults
        self.usageHistory = usageHistory
        self.accountIdentityProvider = accountIdentityProvider
        self.antigravityReader = antigravityReader ?? (startServices ? { @Sendable in AntigravityUsage.read() } : nil)
        self.resetCreditsClient = resetCreditsClient ?? (startServices ? .live : nil)
        self.quotaStateStore = quotaStateStore
        self.servicesEnabled = startServices
        self.computeQueue = computeQueue
        self.providerFactory = providerFactory ?? { provider, store in
            switch provider {
            case .codex: return CodexProvider(store: store)
            case .grok: return GrokProvider(store: store)
            case .claude:
                return ClaudeProvider(store: store, currentSettings: {
                    ClaudeEstimator.mergingCurrentSettings(ClaudeEstimator.loadCurrentSettings(),
                        transcript: usageHistory.latestClaudeContext(), since: ClaudeOAuthUsage.accountScope.since)
                })
            case .copilot: return CopilotProvider(store: store, quotaStateStore: quotaStateStore)
            case .antigravity: return AntigravityProvider()
            }
        }
        let metricsConfiguration = URLSessionConfiguration.ephemeral
        metricsConfiguration.httpCookieStorage = nil
        metricsConfiguration.httpShouldSetCookies = false
        metricsConfiguration.urlCache = nil
        let metricsSession = URLSession(configuration: metricsConfiguration)
        self.metricsReporter = metricsReporter ?? { path, completion in
            guard SourceDistribution.allowsBundledIntegrations else { completion(false); return }
            var request = URLRequest(url: URL(string: "https://reservegauge.com/\(path)")!)
            request.httpMethod = "POST"
            request.timeoutInterval = 8
            let task = metricsSession.dataTask(with: request) { _, response, _ in
                let succeeded = (response as? HTTPURLResponse).map { (200...299).contains($0.statusCode) } == true
                completion(succeeded)
            }
            task.resume()
        }
        self.downloadAttribution = downloadAttribution ?? GuideDownloadAttribution(
            metadata: metricsDefaults.dictionary(forKey: guideAttributionKey) ?? [:])
        var loaded = settingsStore.load()
        if CommandLine.arguments.contains("--onboarding-preview") {
            loaded = .default
            loaded.demoMode = true
        } else if CommandLine.arguments.contains("--demo") {
            // Curated sample data for marketing captures, never persisted.
            loaded.demoMode = true
            loaded.hasOnboarded = true
        }
        if !SourceDistribution.allowsBundledIntegrations { loaded.activityOrbEnabled = false }
        self.settings = loaded
        guard startServices else { return }
        if !loaded.demoMode, !metricsDefaults.bool(forKey: firstLocalReadKey), let attribution = self.downloadAttribution {
            // Survives a normal Sparkle update before first use, then is removed
            // when the first reading is acknowledged. Still only a guide/cohort.
            metricsDefaults.set(attribution.metadata, forKey: guideAttributionKey)
        }
        if loaded.notificationsEnabled {
            NotificationManager.shared.requestAuthorizationIfNeeded()
        }
        // When a background transcript scan finishes, recompute (now instant, the
        // cache is warm) so the Claude estimate fills in without ever blocking a tap.
        usageHistory.onCacheUpdated = { [weak self] in self?.refresh() }
        refresh()
        startProviders()
        // Periodic recompute so countdowns stay current. The providers push a
        // refresh the moment real data changes (dedupe means an unchanged poll is
        // a no-op), so this only needs to keep the minute-scale countdowns honest —
        // 60s is plenty and halves the wakeups vs the old 30s.
        let t = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
                // Detect an external logout or account switch without polling the
                // credits endpoint every minute. Same-account requests stay 6h apart.
                self?.refreshResetCreditsIfStale(maxAge: 6 * 3600)
            }
        }
        t.tolerance = 10            // let macOS coalesce the wakeup (battery)
        RunLoop.main.add(t, forMode: .common)
        refreshTimer = t

        // Scan local token logs now and every 5 minutes (background).
        scanUsageHistory()
        let h = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.scanUsageHistory() }
        }
        h.tolerance = 45
        RunLoop.main.add(h, forMode: .common)
        historyTimer = h

        // Keep the append-only snapshot store bounded: prune on launch (after a
        // short delay so startup isn't blocked) and twice a day. Without this the
        // file and its in-memory decode grow without limit over a long uptime.
        let retention = self.settings.retentionDays
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 8) { [snapshotStore] in
            snapshotStore.compact(retentionDays: retention)
        }
        let p = Timer.scheduledTimer(withTimeInterval: 12 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let days = self.settings.retentionDays
                DispatchQueue.global(qos: .utility).async { self.snapshotStore.compact(retentionDays: days) }
            }
        }
        p.tolerance = 600
        RunLoop.main.add(p, forMode: .common)
        pruneTimer = p

        // Banked Codex resets change rarely (granted occasionally, redeemed when
        // you hit a limit), so poll gently: on launch and every 6h.
        refreshCodexResetCredits()
        // Activity orb: fire the "finished" notification on a done transition,
        // and begin watching now if the feature is already enabled.
        activityMonitor.onDone = { [weak self] provider in
            guard let self, self.settings.activityOrbEnabled else { return }
            NotificationManager.shared.agentFinished(provider, settings: self.settings)
        }
        // Start watching only if enabled AND past the one-time consent (or the
        // hooks are already in place). A fresh install with the default-on orb
        // waits for consent before starting or writing any hooks.
        if settings.activityOrbEnabled && !activityConsentNeeded { activityMonitor.start() }
    }

    // MARK: - Activity orb

    /// True on a fresh install where the orb is on by default but the user has
    /// not yet consented to writing the hooks (and none are already installed).
    var activityConsentNeeded: Bool {
        settings.activityOrbEnabled
            && !settings.activityHooksPrompted
            && !ClaudeActivityHookInstaller.isInstalled()
            && !CodexActivityHookInstaller.isInstalled()
    }

    var activitySubagentHooksInstalled: Bool {
        ClaudeActivityHookInstaller.claudeSubagentsInstalled && CodexActivityHookInstaller.subagentsInstalled
    }

    /// One-time consent accepted: write the hooks and start watching.
    func acceptActivityOrb() { setActivityOrbEnabled(true) }

    /// One-time consent declined: leave Claude/Codex configs untouched.
    func declineActivityOrb() {
        settings.activityHooksPrompted = true
        settings.activityOrbEnabled = false
    }

    func setActivityOrbEnabled(_ on: Bool) {
        guard SourceDistribution.allowsBundledIntegrations else { return }
        settings.activityHooksPrompted = true
        let claude = on ? ClaudeActivityHookInstaller.install() : ClaudeActivityHookInstaller.uninstall()
        let codex = on ? CodexActivityHookInstaller.install() : CodexActivityHookInstaller.uninstall()
        let codexSubagents = CodexActivityHookInstaller.configureSubagents(installing: on)
        let failures = [(claude, "Claude Code"), (codex && codexSubagents, "Codex")].compactMap { $0.0 ? nil : $0.1 }
        activityHookError = failures.isEmpty ? nil :
            "Couldn’t update activity for " + failures.joined(separator: " and ") + ". Check the provider configuration and try again."
        // An unsuccessful removal needs an enabled switch so it can be retried.
        settings.activityOrbEnabled = on ? (claude || codex || codexSubagents) : !failures.isEmpty
        if settings.activityOrbEnabled {
            activityMonitor.start()
            if on && settings.notificationsEnabled { NotificationManager.shared.requestAuthorizationIfNeeded() }
        } else { activityMonitor.stop() }
    }

    func refreshCodexResetCredits() { refreshResetCreditsIfStale(maxAge: 0) }

    /// Resolve identity before using the freshness timestamp. A cached balance
    /// belongs to one account, even when two accounts switch within ten minutes.
    func refreshResetCreditsIfStale(maxAge: TimeInterval = 600, now: Date = Date()) {
        let live = !settings.demoMode && settings.enabledProviders.contains(.codex)
        let account = live ? resetCreditsClient?.currentKey() : nil
        if account != resetCreditsAccount {
            resetCreditsTask?.cancel()
            resetCreditsTask = nil
            resetCreditsAccount = account
            resetCreditsCheckedAt = nil
            resetCreditsRetryAfter = nil
            if liveResetCredits != nil { liveResetCredits = nil }
        }
        guard let account, let client = resetCreditsClient, resetCreditsTask == nil else { return }
        if maxAge > 0, let retry = resetCreditsRetryAfter, now < retry { return }
        if let at = resetCreditsCheckedAt, now.timeIntervalSince(at) < maxAge { return }
        resetCreditsTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = await client.fetch(account)
            guard !Task.isCancelled, let self else { return }
            self.resetCreditsTask = nil
            // The account can change in the CLI while the request is in flight,
            // before either a timer or popover open has noticed the change.
            guard client.currentKey() == account else {
                self.refreshResetCreditsIfStale()
                return
            }
            self.resetCreditsCheckedAt = result == nil ? nil : Date()
            self.resetCreditsRetryAfter = result == nil ? Date().addingTimeInterval(300) : nil
            if self.liveResetCredits != result { self.liveResetCredits = result }
        }
    }

    private func scanUsageHistory() {
        guard !settings.demoMode else { return }   // demo never touches real logs
        usageHistory.refresh(providers: settings.enabledProviders) { [weak self] in self?.refresh() }
    }

    // MARK: - Provider lifecycle

    /// Probe every provider's credential off-main (file reads, `security`, `gh`)
    /// and publish the result so onboarding/Settings can show connect status.
    func refreshConnections() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var result: [Provider: ProviderConnection] = [:]
            for p in Provider.supported { result[p] = AppState.probeConnection(p) }
            DispatchQueue.main.async {
                guard let self else { return }
                if self.providerConnections != result { self.providerConnections = result }
                for (provider, connection) in result where connection.connected {
                    self.liveProviders[provider]?.refreshAvailability()
                }
            }
        }
    }

    /// Credential presence + a one-line fix. Safe to call off-main only.
    nonisolated static func probeConnection(_ provider: Provider) -> ProviderConnection {
        switch provider {
        case .codex:
            return CodexProcessManager.codexPath() != nil
                ? ProviderConnection(connected: true, hint: "")
                : ProviderConnection(connected: false, hint: "Install the Codex CLI and sign in.")
        case .claude:
            if ClaudeOAuthUsage.credentialExists { return ProviderConnection(connected: true, hint: "") }
            if case .notInstalled = ClaudeStatusLineBridgeInstaller.currentStatus().state {
                return ProviderConnection(connected: false, hint: SourceDistribution.allowsBundledIntegrations
                    ? "Open Claude Code and sign in, then tap Connect Claude." : "Open Claude Code and sign in.")
            }
            return ProviderConnection(connected: true, hint: "")
        case .grok:
            return GrokBilling.token() != nil
                ? ProviderConnection(connected: true, hint: "")
                : ProviderConnection(connected: false, hint: "Sign in with the grok CLI (writes ~/.grok/auth.json).")
        case .copilot:
            return CopilotQuota.token() != nil
                ? ProviderConnection(connected: true, hint: "")
                : ProviderConnection(connected: false, hint: "Run `gh auth login`, or install the Copilot CLI.")
        case .antigravity:
            return AntigravityUsage.cliPath() != nil
                ? ProviderConnection(connected: true, hint: "")
                : ProviderConnection(connected: false, hint: "Install the Antigravity CLI and sign in.")
        }
    }

    func startProviders() {
        liveProviders.values.forEach { $0.stop() }
        liveProviders.removeAll()
        providerGenerations.removeAll()
        guard !settings.demoMode else {
            providerHealth = [:]
            return
        }
        for provider in settings.enabledProviders {
            if provider == .antigravity { continue }
            let instance = providerFactory(provider, snapshotStore)
            if instance.isAvailable { pingProviderFound() }
            let generation = UUID()
            providerGenerations[provider] = generation
            instance.start { [weak self] snapshots in
                Task { @MainActor in
                    guard let self, self.providerGenerations[provider] == generation,
                          self.settings.enabledProviders.contains(provider), !self.settings.demoMode else { return }
                    if !snapshots.isEmpty { self.pingFirstLocalRead() }
                    self.refresh()
                }
            }
            liveProviders[provider] = instance
            providerHealth[provider] = instance.health
        }
        refreshAntigravityUsage()
        refresh()
    }

    private func pingFirstLocalRead() { pingOnce(path: "first-local-read", key: firstLocalReadKey) }

    /// A provider's data source exists on this Mac. Sits between "trial started"
    /// and "first local read" in the funnel: if this fires and the read never
    /// does, we are finding the logs but failing to parse them, which is a very
    /// different bug from not finding them at all.
    private func pingProviderFound() { pingOnce(path: "provider-found", key: providerFoundKey) }

    func pingTrialOfferShown() {
        guard !settings.demoMode else { return }
        pingOnce(path: "trial-offer-shown", key: trialOfferShownKey)
    }

    func openPurchase() {
        pingOnce(path: "checkout-opened", key: checkoutOpenedKey)
        NSWorkspace.shared.open(LicenseManager.purchaseURL)
    }

    /// The nearest forecasted limit crossing, used to make the purchase prompt
    /// describe the user's current risk rather than repeat a feature list.
    var purchaseValueLine: String? {
        var best: (Date, String)?
        for provider in sortedEnabledProviders {
            for forecast in [primaryForecast(provider), longForecast(provider)].compactMap({ $0 }) {
                guard let runOut = forecast.runOutAt,
                      let reset = forecast.resetAt,
                      reset > runOut else { continue }
                let line = "\(provider.displayName) runs out \(TimeFormatting.clockWithDay(runOut)), \(TimeFormatting.countdown(reset.timeIntervalSince(runOut))) before reset."
                if best == nil || runOut < best!.0 { best = (runOut, line) }
            }
        }
        return best?.1
    }

    /// Anonymous one-shot funnel ping: no body, no identifiers, just a count.
    /// Only marked as sent once the server confirms, so an offline first launch
    /// retries next time instead of dropping out of the funnel silently.
    private func pingOnce(path: String, key: String) {
        guard !pingsInFlight.contains(key),
              !metricsDefaults.bool(forKey: key) else { return }
        pingsInFlight.insert(key)
        let reportedPath = path == "first-local-read" ? downloadAttribution?.firstReadPath ?? path : path
        let metricsDefaults = self.metricsDefaults
        metricsReporter(reportedPath) { [weak self] succeeded in
            Task { @MainActor in
                if succeeded {
                    metricsDefaults.set(true, forKey: key)
                    if path == "first-local-read" {
                        metricsDefaults.removeObject(forKey: self?.guideAttributionKey ?? "reservegauge.metrics.guide-attribution")
                        self?.downloadAttribution = nil
                    }
                }
                self?.pingsInFlight.remove(key)
            }
        }
    }

    // MARK: - Refresh

    private func currentQuotaUnavailableReasons() -> [Provider: String] {
        guard !settings.demoMode, settings.enabledProviders.contains(.copilot) else { return [:] }
        let reason: String?
        if let provider = liveProviders[.copilot] { reason = provider.unavailableQuotaReason }
        else { reason = quotaStateStore.load()?.unavailableReason }
        return reason.map { [.copilot: $0] } ?? [:]
    }

    private func currentAccountKeys() -> [Provider: String] {
        guard servicesEnabled || accountIdentityProvider != nil, !settings.demoMode else { return [:] }
        return Dictionary(uniqueKeysWithValues: settings.enabledProviders.compactMap { provider in
            accountIdentity(for: provider).map { (provider, $0.key) }
        })
    }

    func refreshAntigravityUsage(force: Bool = false) {
        guard let antigravityReader, settings.showAntigravityUsage, !settings.demoMode,
              antigravityTask == nil else { return }
        let now = Date()
        if !force, let checked = antigravityCheckedAt, now.timeIntervalSince(checked) < 300 { return }
        antigravityCheckedAt = now
        let generation = UUID()
        antigravityGeneration = generation
        let store = snapshotStore
        let queue = computeQueue
        let trackServices = servicesEnabled
        antigravityTask = Task { [weak self] in
            let usage = await Task.detached(priority: .utility, operation: antigravityReader).value
            guard let self else { return }
            if self.antigravityGeneration == generation { self.antigravityTask = nil }
            guard !Task.isCancelled, self.antigravityGeneration == generation,
                  self.settings.showAntigravityUsage, !self.settings.demoMode else { return }
            let fetchedAt = Date()
            switch usage {
            case .current(let groups):
                let snaps = AntigravityUsage.snapshots(from: groups, at: fetchedAt)
                if !snaps.isEmpty {
                    await withCheckedContinuation { continuation in
                        queue.async {
                            for snap in snaps {
                                let prev = store.latest(provider: .antigravity, window: snap.windowKind, limitId: snap.limitId)
                                let changed = prev.map { !$0.sameContent(as: snap) } ?? true
                                let stale = prev.map { snap.timestamp.timeIntervalSince($0.timestamp) >= 290 } ?? true
                                if changed || stale { store.append(snap) }
                            }
                            continuation.resume()
                        }
                    }
                    guard !Task.isCancelled, self.antigravityGeneration == generation,
                          self.settings.showAntigravityUsage, !self.settings.demoMode else { return }
                }
                self.providerHealth[.antigravity] = ProviderHealth(
                    state: .connected, detail: "CLI", lastUpdate: fetchedAt, lastError: nil)
                let reading = AntigravityReading(usage: usage, fetchedAt: fetchedAt)
                if self.antigravityReading != reading { self.antigravityReading = reading }
                if trackServices && !snaps.isEmpty {
                    self.pingProviderFound()
                    self.pingFirstLocalRead()
                }
                self.refresh()
            case .unavailable(let message):
                self.providerHealth[.antigravity] = ProviderHealth(
                    state: .unavailable, detail: message, lastUpdate: nil, lastError: message)
                let reading = AntigravityReading(usage: usage)
                if self.antigravityReading != reading { self.antigravityReading = reading }
                self.refresh()
            case .loading:
                break
            }
        }
    }

    func refreshManually() {
        refreshAntigravityUsage(force: true)
        refresh()
        refreshCodexResetCredits()
    }

    func refresh() {
        refreshAntigravityUsage()
        if refreshRunning { refreshPending = true; return }
        refreshRunning = true
        let settings = self.settings
        let quotaUnavailableReasons = currentQuotaUnavailableReasons()
        let accountKeys = currentAccountKeys()
        let claudeScopeSince = servicesEnabled ? ClaudeOAuthUsage.accountScope.since : nil
        let providers = sortedEnabledProviders
        let liveAntigravityBuckets = self.liveAntigravityBuckets
        let store = snapshotStore
        let history = usageHistory
        let cachedCompute = snapshotComputeCache
        computeQueue.async { [weak self] in
            let now = Date()
            let bundle = AppState.compute(settings: settings, providers: providers,
                                          store: store, history: history, now: now,
                                          quotaUnavailableReasons: quotaUnavailableReasons,
                                          accountKeys: accountKeys, claudeScopeSince: claudeScopeSince,
                                          liveAntigravityBuckets: liveAntigravityBuckets,
                                          computeCache: cachedCompute)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.refreshRunning = false
                let inputsChanged = self.settings.enabledProviders != settings.enabledProviders
                    || self.settings.showAntigravityPartnerModels != settings.showAntigravityPartnerModels
                    || self.settings.demoMode != settings.demoMode
                    || self.settings.forecastBasis != settings.forecastBasis
                    || self.liveAntigravityBuckets != liveAntigravityBuckets
                    || self.currentQuotaUnavailableReasons() != quotaUnavailableReasons
                    || self.currentAccountKeys() != accountKeys
                    || (self.servicesEnabled ? ClaudeOAuthUsage.accountScope.since : nil) != claudeScopeSince
                if self.refreshPending || inputsChanged {
                    self.refreshPending = false
                    self.refresh()
                    return
                }
                // Focus and notification preferences can change without needing
                // another forecast. Never apply their captured, outdated values.
                self.apply(bundle, settings: self.settings, at: now)
            }
        }
    }

    /// Apply a computed bundle on the main actor and fire notifications.
    private func apply(_ bundle: ForecastBundle, settings: AppSettings, at now: Date) {
        // Only assign when changed: @Published fires on every assignment, so an
        // unchanged refresh (periodic timers, provider polls) would needlessly
        // re-render the whole popover. Equality guards make those no-ops free.
        var changed = false
        let extra = !settings.demoMode && settings.enabledProviders.contains(.claude)
            ? (liveProviders[.claude] as? ClaudeProvider)?.extraUsage : nil
        if liveClaudeExtraUsage != extra { liveClaudeExtraUsage = extra; changed = true }
        let grants = !settings.demoMode && settings.enabledProviders.contains(.claude)
            ? (liveProviders[.claude] as? ClaudeProvider)?.resetGrants ?? [] : []
        let activeGrants = grants.filter { ($0.expiresAt ?? .distantFuture) > now }
        if liveClaudeResetGrants != activeGrants { liveClaudeResetGrants = activeGrants; changed = true }
        if quotaUnavailableReasons != bundle.quotaUnavailableReasons { quotaUnavailableReasons = bundle.quotaUnavailableReasons; changed = true }
        snapshotComputeCache = bundle.computeCache
        snapshotIndex = bundle.index
        if workingSnapshots != bundle.snapshots { workingSnapshots = bundle.snapshots; changed = true }
        if forecasts != bundle.forecasts { forecasts = bundle.forecasts; changed = true }
        if paces != bundle.paces { paces = bundle.paces; changed = true }
        if calibrated != bundle.calibrated { calibrated = bundle.calibrated; changed = true }
        if antigravityGroupForecasts != bundle.antigravityGroupForecasts { antigravityGroupForecasts = bundle.antigravityGroupForecasts; changed = true }
        if antigravityGroupPaces != bundle.antigravityGroupPaces { antigravityGroupPaces = bundle.antigravityGroupPaces; changed = true }
        if antigravityGroupCalibrated != bundle.antigravityGroupCalibrated { antigravityGroupCalibrated = bundle.antigravityGroupCalibrated; changed = true }
        if claudeCurrent != bundle.claudeCurrent { claudeCurrent = bundle.claudeCurrent; changed = true }
        if recommendations != bundle.recommendations { recommendations = bundle.recommendations; changed = true }
        if changed || lastRefresh == nil { lastRefresh = now }

        ensureEnabledFocus()
        if settings.focusedProvider == .codex, settings.focusedWindow == .fiveHour,
           forecast(.codex, .fiveHour) == nil, let long = longForecast(.codex) ?? forecast(.codex, .monthly) {
            self.settings.focusedWindow = long.windowKind
        }
        // A chart focused on Grok's former window follows the one it reports now.
        if settings.focusedProvider == .grok, forecast(.grok, settings.focusedWindow) == nil,
           let current = longForecast(.grok) ?? forecast(.grok, .monthly) {
            self.settings.focusedWindow = current.windowKind
        }
        if settings.focusedProvider == .claude, settings.focusedWindow == .fiveHour,
           forecast(.claude, .fiveHour) == nil,
           forecast(.claude, .sevenDay) != nil {
            self.settings.focusedWindow = .sevenDay
        }
        if settings.focusedProvider == .antigravity, forecast(.antigravity, settings.focusedWindow) == nil,
           let available = longForecast(.antigravity) ?? primaryForecast(.antigravity) {
            self.settings.focusedWindow = available.windowKind
        }
        if settings.focusAuto,
           forecast(settings.focusedProvider, settings.focusedWindow)?.isInactiveWindow == true,
           let weekly = longForecast(settings.focusedProvider),
           let reset = weekly.resetAt, reset > now {
            self.settings.focusedWindow = weekly.windowKind
        }

        // Auto-focus the most at-risk window so the chart shows what matters now
        // without the user hunting for it. Only when not manually pinned.
        if settings.focusAuto, let urgent = mostUrgentSeries() {
            if self.settings.focusedProvider != urgent.0 { self.settings.focusedProvider = urgent.0 }
            if self.settings.focusedWindow != urgent.1 { self.settings.focusedWindow = urgent.1 }
        }
        var health = providerHealth
        for (provider, instance) in liveProviders { health[provider] = instance.health }
        if health != providerHealth { providerHealth = health }
        guard servicesEnabled else { return }
        if !settings.demoMode {
            // Grade only a forecast accepted for display, using the actual
            // reading's timestamp/value, not the time this screen refreshed.
            computeQueue.async {
                for (id, observation) in bundle.observations where observation.provider != .antigravity {
                    if let forecast = bundle.forecasts[id] {
                        ForecastLedger.record(forecast, observation: observation, now: now)
                    }
                }
                for (bucketKey, observation) in bundle.antigravityGroupObservations {
                    if let forecast = bundle.antigravityGroupForecasts[bucketKey] {
                        ForecastLedger.record(forecast, observation: observation, now: now)
                    }
                }
            }
        }
        // The usage/pace/forecast/budget warnings + weekly recap are opt-out as a group.
        if settings.notifyUsageWarnings && settings.notificationsEnabled && !settings.demoMode {
            var warnings = bundle.forecasts.values.compactMap { forecast -> NotificationManager.WindowWarning? in
                guard forecast.provider != .antigravity,
                      forecast.provider != .claude || ClaudeOAuthUsage.forecastsReliable,
                      let reading = bundle.observations[forecast.id] ?? latestSnapshot(forecast.provider, forecast.windowKind),
                      NotificationManager.eligibleForWarnings(reading, health: providerHealth[forecast.provider], now: now)
                else { return nil }
                // A scoped Claude weekly quota must be named separately from its account quota.
                let scoped = forecast.provider == .claude && forecast.windowKind == .weekly
                    && self.forecast(.claude, .sevenDay) != nil
                let label = scoped ? (reading.limitName ?? "Model weekly") : forecast.windowKind.displayName
                let pace = scoped || forecast.windowKind == .fiveHour ? nil : bundle.paces[forecast.provider]
                return .init(forecast: forecast, label: label, pace: pace)
            }
            let visibleAg = visibleAntigravityGroups
            warnings += Self.buildAntigravityWarnings(
                settings: settings,
                visibleGroups: visibleAg,
                windowsByGroup: { antigravityWindows(for: $0) },
                forecasts: bundle.antigravityGroupForecasts,
                observation: { bundle.antigravityGroupObservations[$0] ?? bundle.index.antigravityLatestByKey[$0] },
                paces: bundle.antigravityGroupPaces,
                health: providerHealth[.antigravity],
                now: now
            )
            NotificationManager.shared.evaluate(warnings: warnings, settings: settings, now: now)
            NotificationManager.shared.evaluateBudget(claudeExtraUsage, settings: settings)
            NotificationManager.shared.weeklyRecap(text: weeklyRecapText(), settings: settings)
        }
        recordActiveAccounts(forecasts: bundle.forecasts, settings: settings, now: now)
        let agResets = Self.buildAntigravityResetReminders(
            settings: settings,
            visibleGroups: visibleAntigravityGroups,
            windowsByGroup: { antigravityWindows(for: $0) },
            forecasts: bundle.antigravityGroupForecasts
        )
        NotificationManager.shared.evaluateResets(forecasts: Array(bundle.forecasts.values),
                                                  accounts: otherAccounts, settings: settings,
                                                  antigravityResets: agResets)
    }

    func antigravityWarnings(now: Date = Date()) -> [NotificationManager.WindowWarning] {
        Self.buildAntigravityWarnings(
            settings: settings,
            visibleGroups: visibleAntigravityGroups,
            windowsByGroup: { antigravityWindows(for: $0) },
            forecasts: antigravityGroupForecasts,
            observation: { snapshotIndex.antigravityLatestByKey[$0] },
            paces: antigravityGroupPaces,
            health: providerHealth[.antigravity],
            now: now
        )
    }

    func antigravityResetReminders() -> [NotificationManager.AntigravityResetReminder] {
        Self.buildAntigravityResetReminders(
            settings: settings,
            visibleGroups: visibleAntigravityGroups,
            windowsByGroup: { antigravityWindows(for: $0) },
            forecasts: antigravityGroupForecasts
        )
    }

    private static func buildAntigravityWarnings(
        settings: AppSettings,
        visibleGroups: [(key: String?, displayName: String)],
        windowsByGroup: (String?) -> [WindowKind],
        forecasts: [AntigravityUsage.BucketKey: ForecastResult],
        observation: (AntigravityUsage.BucketKey) -> UsageSnapshot?,
        paces: [String?: PaceResult],
        health: ProviderHealth?,
        now: Date
    ) -> [NotificationManager.WindowWarning] {
        guard settings.enabledProviders.contains(.antigravity) else { return [] }
        var warnings: [NotificationManager.WindowWarning] = []
        for group in visibleGroups {
            let shortName = AntigravityUsage.shortGroupName(group.displayName)
            for window in windowsByGroup(group.key) {
                let bucketKey = AntigravityUsage.BucketKey(groupKey: group.key, windowKind: window)
                guard let forecast = forecasts[bucketKey],
                      let reading = observation(bucketKey),
                      NotificationManager.eligibleForWarnings(reading, health: health, now: now)
                else { continue }
                let label = visibleGroups.count > 1
                    ? "\(shortName) · \(forecast.windowKind.displayName)"
                    : forecast.windowKind.displayName
                let keyPrefix = "antigravity-\(group.key ?? "default")-\(forecast.windowKind.rawValue)"
                let pace = forecast.windowKind == .fiveHour ? nil : paces[group.key]
                warnings.append(.init(forecast: forecast, label: label, pace: pace, keyPrefix: keyPrefix))
            }
        }
        return warnings
    }

    private static func buildAntigravityResetReminders(
        settings: AppSettings,
        visibleGroups: [(key: String?, displayName: String)],
        windowsByGroup: (String?) -> [WindowKind],
        forecasts: [AntigravityUsage.BucketKey: ForecastResult]
    ) -> [NotificationManager.AntigravityResetReminder] {
        guard settings.enabledProviders.contains(.antigravity) else { return [] }
        return visibleGroups.flatMap { group -> [NotificationManager.AntigravityResetReminder] in
            let shortName = AntigravityUsage.shortGroupName(group.displayName)
            return windowsByGroup(group.key).compactMap { window in
                let bucketKey = AntigravityUsage.BucketKey(groupKey: group.key, windowKind: window)
                guard let forecast = forecasts[bucketKey],
                      let resetAt = forecast.resetAt else { return nil }
                let winText = window == .fiveHour ? "5-hour" : window.displayName
                let label = visibleGroups.count > 1 ? "\(shortName) \(winText)" : winText
                return NotificationManager.AntigravityResetReminder(
                    id: "scheduled-antigravity-\(group.key ?? "default")-\(window.rawValue)-reset",
                    label: label,
                    resetAt: resetAt
                )
            }
        }
    }

    /// Note each enabled provider's currently signed-in account and its reset
    /// windows, then publish the *other* (previously seen) accounts so the UI can
    /// keep their reset countdowns visible after a switch.
    private func recordActiveAccounts(forecasts: [String: ForecastResult], settings: AppSettings, now: Date) {
        guard !settings.demoMode else {
            // Curated sample so the card is visible in demo / marketing captures.
            otherAccounts = [
                RememberedAccount(provider: .claude, accountKey: "demo",
                    label: "Max 5x · other account",
                    windows: [
                        RememberedWindow(windowKind: .fiveHour, usedPercent: 100,
                                         resetAt: now.addingTimeInterval(2 * 3600 + 14 * 60)),
                        RememberedWindow(windowKind: .sevenDay, usedPercent: 0,
                                         resetAt: now.addingTimeInterval(3 * 86_400)),
                    ], lastSeen: now)
            ]
            return
        }
        var activeKeys: [Provider: String] = [:]
        for provider in settings.enabledProviders {
            guard let identity = accountIdentity(for: provider) else { continue }
            activeKeys[provider] = identity.key
            accountRegistry.record(provider: provider, accountKey: identity.key,
                                   label: identity.label, snapshots: workingSnapshots, now: now)
        }
        accountRegistry.prune(olderThan: 14, now: now)
        var others: [RememberedAccount] = []
        for provider in settings.enabledProviders {
            others += accountRegistry.inactive(provider: provider, activeKey: activeKeys[provider])
        }
        if others != otherAccounts { otherAccounts = others }
    }

    /// Identify the signed-in account for a provider. Codex keys on its stable
    /// account_id; Claude keys on a local hash of its authenticated account/org UUIDs.
    private func accountIdentity(for provider: Provider) -> (key: String, label: String)? {
        if let accountIdentityProvider { return accountIdentityProvider(provider) }
        if provider == .codex {
            return CodexAccount.current()
        }
        if provider == .claude {
            guard let key = ClaudeOAuthUsage.accountKey else { return nil }
            let label = ClaudeOAuthUsage.personalTierLabel
                ?? ClaudeOAuthUsage.subscriptionType?.capitalized
                ?? "Claude account"
            return (key, label)
        }
        return nil
    }

    /// Pure forecast computation, safe to run off the main thread (uses only the
    /// thread-safe store/history and value-type settings).
    nonisolated private static func compute(settings: AppSettings, providers: [Provider],
                                            store: SnapshotStore, history: UsageHistory,
                                            now: Date, quotaUnavailableReasons: [Provider: String],
                                            accountKeys: [Provider: String], claudeScopeSince: Date?,
                                            liveAntigravityBuckets: Set<AntigravityUsage.BucketKey>? = nil,
                                            computeCache: SnapshotComputeCache?) -> ForecastBundle {
        let (snaps, index, nextComputeCache) = workingSnapshotsAndIndex(
            settings: settings, providers: providers, store: store, history: history,
            now: now, accountKeys: accountKeys, claudeScopeSince: claudeScopeSince,
            computeCache: computeCache)
        // Bridge meta (effort/thinking) merged with the transcript's current
        // model, which stays fresh on every surface incl. the Desktop app.
        // Skip the real-transcript model lookup in demo mode: it scans the
        // user's actual Claude logs (irrelevant to a demo) and the queue.sync can
        // contend with the init-time history scan. Demo snapshots carry their own
        // model display name, so the chips still populate.
        let claudeCurrent = (settings.enabledProviders.contains(.claude) && !settings.demoMode)
            ? ClaudeEstimator.mergingCurrentSettings(ClaudeEstimator.loadCurrentSettings(),
                                                  transcript: history.latestClaudeContext(), now: now, since: claudeScopeSince)
            : nil
        if settings.enabledProviders.contains(.claude) && !settings.demoMode {
            ClaudeEffortCalibration.learn(snaps: snaps, history: history)
        }
        var newForecasts: [String: ForecastResult] = [:]
        var observations: [String: UsageSnapshot] = [:]
        var newPaces: [Provider: PaceResult] = [:]
        var newCalibrated: [Provider: CalibratedProjection] = [:]
        var newAntigravityForecasts: [AntigravityUsage.BucketKey: ForecastResult] = [:]
        var newAntigravityObservations: [AntigravityUsage.BucketKey: UsageSnapshot] = [:]
        var newAntigravityPaces: [String?: PaceResult] = [:]
        var newAntigravityCalibrated: [String?: CalibratedProjection] = [:]
        var recInputs: [RecommendationEngine.Input] = []

        for provider in providers where quotaUnavailableReasons[provider] == nil {
            if provider == .antigravity {
                let showPartner = settings.showAntigravityPartnerModels
                let liveAntigravityGroups = liveAntigravityBuckets.map { Set($0.compactMap(\.groupKey)) }
                var bestVisible: [WindowKind: (forecast: ForecastResult, latest: UsageSnapshot?, pace: PaceResult?, calibration: CalibratedProjection?)] = [:]
                for groupKey in index.antigravityGroupOrder {
                    if let liveAntigravityGroups, !(groupKey.map { liveAntigravityGroups.contains($0) } ?? false) {
                        continue
                    }
                    let rawName = groupKey.flatMap { index.antigravityGroupNames[$0] } ?? groupKey
                    let visible = showPartner || !AntigravityUsage.isPartnerGroupName(rawName)
                    let windows = index.antigravityWindowsByGroup[groupKey] ?? []
                    for window in windows {
                        let bucketKey = AntigravityUsage.BucketKey(groupKey: groupKey, windowKind: window)
                        if let liveAntigravityBuckets, !liveAntigravityBuckets.contains(bucketKey) {
                            continue
                        }
                        let series = index.antigravitySeriesByKey[bucketKey] ?? []
                        let calSuffix = groupKey ?? "default"
                        let calKey = "antigravity-\(calSuffix)-long"
                        let selection = ForecastEngine.selection(
                            provider: .antigravity, window: window, snapshots: series,
                            basis: settings.forecastBasis, now: now,
                            allowCalibration: !settings.demoMode,
                            reliableConfidence: true
                        ) { anchor, readings, time in
                            CalibratedForecast.project(provider: .antigravity, longSnapshot: anchor,
                                                       history: history, quotaSnapshots: readings, effortScale: 1.0,
                                                       calibrationFactor: ForecastCalibration.factor(calKey), now: time)
                        }
                        let result = selection.forecast
                        newAntigravityForecasts[bucketKey] = result
                        let latest = index.antigravityLatestByKey[bucketKey]
                        if [.sevenDay, .weekly, .monthly].contains(window), let latest {
                            newAntigravityObservations[bucketKey] = latest
                        }
                        var groupPace: PaceResult?
                        if [.sevenDay, .weekly, .monthly].contains(window), let latest {
                            let p = PaceCalculator.pace(snapshot: latest, now: now)
                            newAntigravityPaces[groupKey] = p
                            groupPace = p
                        }
                        if let cp = selection.calibration, let anchor = selection.anchor {
                            newAntigravityCalibrated[groupKey] = cp
                            if cp.quotaEvidenceStart == nil {
                                ForecastCalibration.observe(key: calKey, resetAt: anchor.resetAt,
                                                            currentUsed: anchor.usedPercent, predictedFinalUsed: cp.projectedUsedAtReset)
                            } else {
                                ForecastCalibration.discardTracking(calKey)
                            }
                        }
                        guard visible else { continue }
                        let replace = bestVisible[window].map { isMoreUrgent(result, than: $0.forecast) } ?? true
                        if replace {
                            bestVisible[window] = (result, latest, groupPace, selection.calibration)
                        }
                    }
                }
                for (window, best) in bestVisible {
                    newForecasts[best.forecast.id] = best.forecast
                    if [.sevenDay, .weekly, .monthly].contains(window), let latest = best.latest {
                        observations[best.forecast.id] = latest
                    }
                }
                let longBest = bestVisible[.sevenDay] ?? bestVisible[.weekly] ?? bestVisible[.monthly]
                if let pace = longBest?.pace { newPaces[.antigravity] = pace }
                if let cp = longBest?.calibration { newCalibrated[.antigravity] = cp }
                if !bestVisible.isEmpty {
                    recInputs.append(.init(
                        provider: .antigravity,
                        fiveHour: bestVisible[.fiveHour]?.forecast,
                        longWindow: longBest?.forecast,
                        pace: longBest?.pace,
                        snapshot: bestVisible[.fiveHour]?.latest
                    ))
                }
                continue
            }

            let windows = index.windowsByProvider[provider] ?? []
            var fiveHour: ForecastResult?
            var longWindow: ForecastResult?
            var pace: PaceResult?
            var latestSnap: UsageSnapshot?

            for window in windows {
                let seriesKey = SeriesKey(provider: provider, windowKind: window)
                let series = index.seriesByKey[seriesKey] ?? []
                let scopedAlongsideAggregate = window == .weekly && windows.contains(.sevenDay)
                let calKey = "\(provider.rawValue)-long"
                let selection = ForecastEngine.selection(
                    provider: provider, window: window, snapshots: series,
                    basis: settings.forecastBasis, now: now,
                    allowCalibration: !settings.demoMode && !scopedAlongsideAggregate,
                    reliableConfidence: provider != .claude || ClaudeOAuthUsage.forecastsReliable
                ) { anchor, readings, time in
                    let effortScale = AppState.claudeEffortScale(
                        provider: provider, snaps: snaps, current: claudeCurrent, now: time)
                    return CalibratedForecast.project(provider: provider, longSnapshot: anchor,
                                                      history: history, quotaSnapshots: readings, effortScale: effortScale,
                                                      calibrationFactor: ForecastCalibration.factor(calKey), now: time)
                }
                let result = selection.forecast
                newForecasts[result.id] = result
                let latest = index.latestBySeries[seriesKey]
                if window == .fiveHour { fiveHour = result; latestSnap = latest }
                if [.sevenDay, .weekly, .monthly].contains(window) {
                    if let latest { observations[result.id] = latest }
                    if !scopedAlongsideAggregate {
                        longWindow = result
                        if let latest {
                            let p = PaceCalculator.pace(snapshot: latest, now: now)
                            newPaces[provider] = p
                            pace = p
                        }
                    }
                }
                if let cp = selection.calibration, let anchor = selection.anchor {
                    newCalibrated[provider] = cp
                    if cp.quotaEvidenceStart == nil {
                        ForecastCalibration.observe(key: calKey, resetAt: anchor.resetAt,
                                                    currentUsed: anchor.usedPercent, predictedFinalUsed: cp.projectedUsedAtReset)
                    } else {
                        ForecastCalibration.discardTracking(calKey)
                    }
                }
            }

            recInputs.append(.init(provider: provider, fiveHour: fiveHour,
                                   longWindow: longWindow, pace: pace, snapshot: latestSnap))
        }

        return ForecastBundle(
            snapshots: snaps,
            index: index,
            computeCache: nextComputeCache,
            observations: observations,
            forecasts: newForecasts,
            paces: newPaces,
            calibrated: newCalibrated,
            antigravityGroupForecasts: newAntigravityForecasts,
            antigravityGroupObservations: newAntigravityObservations,
            antigravityGroupPaces: newAntigravityPaces,
            antigravityGroupCalibrated: newAntigravityCalibrated,
            recommendations: RecommendationEngine.recommendations(for: recInputs),
            claudeCurrent: claudeCurrent, quotaUnavailableReasons: quotaUnavailableReasons)
    }

    nonisolated private static func isMoreUrgent(_ lhs: ForecastResult, than rhs: ForecastResult) -> Bool {
        if lhs.status.severity != rhs.status.severity { return lhs.status.severity > rhs.status.severity }
        switch (lhs.runOutAt, rhs.runOutAt) {
        case let (l?, r?): if l != r { return l < r }
        case (_?, nil): return true
        case (nil, _?): return false
        case (nil, nil): break
        }
        let lProj = lhs.projectedUsedAtReset ?? lhs.currentUsedPercent
        let rProj = rhs.projectedUsedAtReset ?? rhs.currentUsedPercent
        if lProj != rProj { return lProj > rProj }
        return lhs.currentUsedPercent > rhs.currentUsedPercent
    }

    /// Ratio of the user's CURRENT effort multiplier to the effort the recent
    /// real readings were taken at (1.0 when unknown or unchanged). Used to scale
    /// projected future burn so switching effort updates the forecast.
    nonisolated private static func claudeEffortScale(
        provider: Provider, snaps: [UsageSnapshot], current: ClaudeEstimator.CurrentSettings?, now: Date
    ) -> Double {
        guard provider == .claude, current?.isMixed != true, let cur = current?.effortLevel,
              let recent = snaps.filter({ $0.provider == .claude
                  && $0.source == "claude.statusline" && $0.effortLevel != nil
                  && $0.modelId == current?.modelId && $0.timestamp <= now
                  && now.timeIntervalSince($0.timestamp) <= 3600 })
                  .max(by: { $0.timestamp < $1.timestamp })?.effortLevel,
              cur.lowercased() != recent.lowercased() else { return 1.0 }
        // Prefer the rate measured from the user's own history; fall back to the
        // generic multiplier table until enough samples exist.
        if let measured = ClaudeEffortCalibration.measuredScale(current: cur, recent: recent) {
            return measured
        }
        guard let mc = ScenarioMultipliers.effortMultiplier(provider: .claude, effort: cur),
              let mr = ScenarioMultipliers.effortMultiplier(provider: .claude, effort: recent),
              mr > 0 else { return 1.0 }
        return mc / mr
    }

    /// Short summary for the weekly recap notification.
    private func weeklyRecapText() -> String {
        var parts: [String] = []
        for provider in sortedEnabledProviders {
            guard let long = longForecast(provider) else { continue }
            var s = "\(provider.displayName): \(NumberFormatting.percent(long.currentUsedPercent)) of weekly used"
            let series = usageHistory.recentSeries(provider, days: 7).filter { $0.tokens > 0 }
            if let heaviest = series.max(by: { $0.tokens < $1.tokens }) {
                s += ", heaviest \(heaviest.day.suffix(5))"
            }
            parts.append(s)
        }
        return parts.joined(separator: ". ")
    }

    nonisolated private static func workingSnapshotsAndIndex(
        settings: AppSettings, providers: [Provider],
        store: SnapshotStore, history: UsageHistory,
        now: Date, accountKeys: [Provider: String], claudeScopeSince: Date?,
        computeCache: SnapshotComputeCache?
    ) -> (snapshots: [UsageSnapshot], index: SnapshotIndex, computeCache: SnapshotComputeCache?) {
        if settings.demoMode {
            let demo = providers.flatMap { DemoProvider.history(for: $0, now: now) }
            return (demo, buildSnapshotIndex(from: demo), nil)
        }
        let (all, version) = store.allWithVersion()
        let visible: [UsageSnapshot]
        let visibleIndex: SnapshotIndex
        let hideShort: Bool
        let nextCache: SnapshotComputeCache
        if let cached = computeCache,
           cached.storeVersion == version,
           cached.enabledProviders == settings.enabledProviders,
           cached.accountKeys == accountKeys,
           cached.claudeScopeSince == claudeScopeSince,
           !cached.hasFutureSnapshots {
            visible = cached.snapshots
            visibleIndex = cached.index
            hideShort = cached.hideShort
            nextCache = cached
        } else {
            var hasFuture = false
            var allPass = true
            for s in all {
                if s.timestamp > now {
                    hasFuture = true
                    allPass = false
                    break
                }
                let ok = settings.enabledProviders.contains(s.provider)
                    && s.belongsToAccount(accountKeys[s.provider], unattributedSince: claudeScopeSince)
                    && !(s.provider == .codex && s.source == "codex.app-server"
                         && s.limitId != nil && s.limitId != "codex")
                if !ok { allPass = false }
            }
            if !hasFuture && !allPass {
                hasFuture = all.contains { $0.timestamp > now }
            }
            var stored = allPass ? all : all.filter {
                settings.enabledProviders.contains($0.provider) && $0.timestamp <= now
                    && $0.belongsToAccount(accountKeys[$0.provider], unattributedSince: claudeScopeSince)
                    && !($0.provider == .codex && $0.source == "codex.app-server"
                         && $0.limitId != nil && $0.limitId != "codex")
            }
            if let account = accountKeys[.codex],
               UsageSnapshot.latestCodexFiveHourEvidence(in: stored, accountKey: account)?.codexHasFiveHourLimit == false {
                stored.removeAll { $0.provider == .codex && $0.windowKind == .fiveHour }
            }
            if settings.enabledProviders.contains(.claude) {
                hideShort = accountKeys[.claude].map { account in
                    let oauth = stored.filter { $0.provider == .claude && $0.accountKey == account && $0.source == ClaudeOAuthUsage.source }
                    guard let latest = oauth.lazy.filter({ $0.windowKind == .sevenDay }).max(by: { $0.timestamp < $1.timestamp }),
                          latest.claudeFiveHourLimitAbsent == true else { return false }
                    return !oauth.contains {
                        $0.timestamp >= latest.timestamp && ($0.windowKind == .fiveHour
                            || ($0.windowKind == .sevenDay && $0.claudeFiveHourLimitAbsent != true))
                    }
                } ?? false
                visible = hideShort ? stored.filter { $0.provider != .claude || $0.windowKind != .fiveHour } : stored
            } else {
                hideShort = false
                visible = stored
            }
            visibleIndex = buildSnapshotIndex(from: visible)
            nextCache = SnapshotComputeCache(
                storeVersion: version,
                enabledProviders: settings.enabledProviders,
                accountKeys: accountKeys,
                claudeScopeSince: claudeScopeSince,
                hasFutureSnapshots: hasFuture,
                hideShort: hideShort,
                snapshots: visible,
                index: visibleIndex
            )
        }
        guard settings.enabledProviders.contains(.claude),
              ClaudeEstimator.useAccountScope(key: accountKeys[.claude], since: claudeScopeSince) else {
            return (visible, visibleIndex, nextCache)
        }
        let augmented = augmentClaude(visible, history: history, now: now, hideShort: hideShort)
        let finalIndex = augmented.count == visible.count ? visibleIndex : buildSnapshotIndex(from: augmented)
        return (augmented, finalIndex, nextCache)
    }

    nonisolated private static func buildSnapshotIndex(from snaps: [UsageSnapshot]) -> SnapshotIndex {
        var rawSeriesByKey: [SeriesKey: [UsageSnapshot]] = [:]
        var rawWindowsByProvider: [Provider: [WindowKind]] = [:]
        var availableOrder: [(Provider, WindowKind)] = []
        var latestBySeries: [SeriesKey: UsageSnapshot] = [:]
        var latestByProvider: [Provider: UsageSnapshot] = [:]
        var rawAntigravitySeries: [AntigravityUsage.BucketKey: [UsageSnapshot]] = [:]
        var antigravityLatestByKey: [AntigravityUsage.BucketKey: UsageSnapshot] = [:]
        var antigravityGroupNames: [String: String] = [:]
        var antigravityGroupOrder: [String?] = []
        var antigravityGroupSeen = Set<String?>()
        var antigravityWindowsByGroup: [String?: [WindowKind]] = [:]
        var latestClaudeLive: UsageSnapshot?
        var hasClaude = false

        for s in snaps {
            let key = SeriesKey(provider: s.provider, windowKind: s.windowKind)
            if rawSeriesByKey[key] == nil {
                rawWindowsByProvider[s.provider, default: []].append(s.windowKind)
                availableOrder.append((s.provider, s.windowKind))
            }
            rawSeriesByKey[key, default: []].append(s)

            // Match `.max { $0.timestamp < $1.timestamp }` (first max wins ties).
            if let cur = latestBySeries[key] {
                if s.timestamp > cur.timestamp { latestBySeries[key] = s }
            } else {
                latestBySeries[key] = s
            }
            if let cur = latestByProvider[s.provider] {
                if s.timestamp > cur.timestamp { latestByProvider[s.provider] = s }
            } else {
                latestByProvider[s.provider] = s
            }
            if s.provider == .antigravity {
                let groupKey = AntigravityUsage.groupKey(for: s)
                if antigravityGroupSeen.insert(groupKey).inserted {
                    antigravityGroupOrder.append(groupKey)
                }
                if let groupKey, let rawName = s.limitName?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !rawName.isEmpty, antigravityGroupNames[groupKey] == nil {
                    antigravityGroupNames[groupKey] = rawName
                }
                let bucketKey = AntigravityUsage.BucketKey(groupKey: groupKey, windowKind: s.windowKind)
                if rawAntigravitySeries[bucketKey] == nil {
                    antigravityWindowsByGroup[groupKey, default: []].append(s.windowKind)
                }
                rawAntigravitySeries[bucketKey, default: []].append(s)
                if let cur = antigravityLatestByKey[bucketKey] {
                    if s.timestamp > cur.timestamp { antigravityLatestByKey[bucketKey] = s }
                } else {
                    antigravityLatestByKey[bucketKey] = s
                }
            } else if s.provider == .claude {
                hasClaude = true
                if ClaudeEstimator.liveSources.contains(s.source) {
                    if let cur = latestClaudeLive {
                        if s.timestamp > cur.timestamp { latestClaudeLive = s }
                    } else {
                        latestClaudeLive = s
                    }
                }
            }
        }

        func sortedSeriesMap<K: Hashable>(_ raw: [K: [UsageSnapshot]]) -> [K: [UsageSnapshot]] {
            var out: [K: [UsageSnapshot]] = [:]
            out.reserveCapacity(raw.count)
            for (key, series) in raw {
                var alreadySorted = true
                if series.count > 1 {
                    for i in 1..<series.count where series[i].timestamp < series[i - 1].timestamp {
                        alreadySorted = false
                        break
                    }
                }
                out[key] = alreadySorted ? series : series.sorted { $0.timestamp < $1.timestamp }
            }
            return out
        }

        let sortedSeriesByKey = sortedSeriesMap(rawSeriesByKey)
        let sortedAntigravitySeries = sortedSeriesMap(rawAntigravitySeries)
        for (groupKey, windows) in antigravityWindowsByGroup {
            antigravityWindowsByGroup[groupKey] = windows.sorted { order($0) < order($1) }
        }

        // Grok reports one window; keep only its latest window kind.
        let grokWindow = latestByProvider[.grok]?.windowKind
        var windowsByProvider: [Provider: [WindowKind]] = [:]
        for (provider, windows) in rawWindowsByProvider {
            if provider == .grok, let grokWindow {
                windowsByProvider[provider] = [grokWindow]
            } else {
                windowsByProvider[provider] = windows.sorted { order($0) < order($1) }
            }
        }

        let filteredOrder = availableOrder.filter { $0.0 != .grok || $0.1 == grokWindow }
        let allAvailableSeries = filteredOrder.sorted { order($0.1) < order($1.1) }

        return SnapshotIndex(
            seriesByKey: sortedSeriesByKey,
            windowsByProvider: windowsByProvider,
            allAvailableSeries: allAvailableSeries,
            latestBySeries: latestBySeries,
            latestByProvider: latestByProvider,
            antigravitySeriesByKey: sortedAntigravitySeries,
            antigravityLatestByKey: antigravityLatestByKey,
            antigravityGroupNames: antigravityGroupNames,
            antigravityGroupOrder: antigravityGroupOrder,
            antigravityWindowsByGroup: antigravityWindowsByGroup,
            latestClaudeLive: latestClaudeLive,
            hasClaudeSnapshot: hasClaude
        )
    }

    /// Prefer live Claude readings (status line OR OAuth); fall back to
    /// transcript-based estimates. Calibrates the estimator from any fresh live
    /// reading, then, for each window lacking one, appends an estimated snapshot
    /// so the predictor still shows Claude between live readings.
    nonisolated private static func augmentClaude(_ snaps: [UsageSnapshot], history: UsageHistory, now: Date, hideShort: Bool) -> [UsageSnapshot] {
        ClaudeEstimator.calibrate(from: snaps, history: history, now: now)
        var result = snaps
        for est in ClaudeEstimator.estimatedSnapshots(history: history, now: now) {
            if hideShort && est.windowKind == .fiveHour { continue }
            let hasFreshLive = snaps.contains {
                $0.provider == .claude && $0.windowKind == est.windowKind
                    && ClaudeEstimator.liveSources.contains($0.source)
                    && now.timeIntervalSince($0.timestamp) < ClaudeEstimator.staleAfter
            }
            if !hasFreshLive { result.append(est) }
        }
        return result
    }

    nonisolated private static func order(_ w: WindowKind) -> Int {
        switch w {
        case .fiveHour: return 0
        case .sevenDay, .weekly: return 1
        case .monthly: return 2
        case .unknown: return 3
        }
    }

    var sortedEnabledProviders: [Provider] {
        Provider.allCases.filter { settings.enabledProviders.contains($0) }
    }

    // MARK: - Accessors for the UI

    /// Current forecast for `(provider, window)`. For `.antigravity`, reflects
    /// the binding (most urgent visible) model group; use
    /// `antigravityForecast(groupKey:window:)` or `series(_:_:)` when reading a
    /// pinned group chart.
    func forecast(_ provider: Provider, _ window: WindowKind) -> ForecastResult? {
        forecasts["\(provider.rawValue)-\(window.rawValue)"]
    }

    func primaryForecast(_ provider: Provider) -> ForecastResult? {
        // Monthly-only providers (Grok) have no 5h window; fall back to monthly so
        // the card's primary row still renders.
        forecast(provider, .fiveHour) ?? forecast(provider, .monthly)
    }

    func longForecast(_ provider: Provider) -> ForecastResult? {
        forecast(provider, .sevenDay) ?? forecast(provider, .weekly)
    }

    func latestSnapshot(_ provider: Provider, _ window: WindowKind) -> UsageSnapshot? {
        if provider == .antigravity {
            let groupKey = activeAntigravityGroupKey(for: window)
            let bucketKey = AntigravityUsage.BucketKey(groupKey: groupKey, windowKind: window)
            if let liveBuckets = liveAntigravityBuckets, !liveBuckets.contains(bucketKey) {
                return nil
            }
            return snapshotIndex.antigravityLatestByKey[bucketKey]
                ?? snapshotIndex.latestBySeries[SeriesKey(provider: provider, windowKind: window)]
        }
        return snapshotIndex.latestBySeries[SeriesKey(provider: provider, windowKind: window)]
    }

    func scenarios(_ provider: Provider, window: WindowKind = .fiveHour) -> [ScenarioResult] {
        guard let f = forecast(provider, window),
              let snap = latestSnapshot(provider, window) else { return [] }
        let current = provider == .claude
            ? ClaudeEstimator.withCurrentSettings(snap, settings: claudeCurrent, now: Date(), forCollection: false)
            : snap
        return ScenarioEngine.scenarios(forecast: f, snapshot: current, history: workingSnapshots)
    }

    func series(_ provider: Provider, _ window: WindowKind) -> [UsageSnapshot] {
        if provider == .antigravity {
            let groupKey = activeAntigravityGroupKey(for: window)
            return antigravitySeries(groupKey: groupKey, window: window)
        }
        return snapshotIndex.seriesByKey[SeriesKey(provider: provider, windowKind: window)] ?? []
    }

    var visibleAntigravityGroups: [(key: String?, displayName: String)] {
        let showPartner = settings.showAntigravityPartnerModels
        let liveKeys = liveAntigravityGroupKeys
        let ordered = snapshotIndex.antigravityGroupOrder.compactMap { groupKey -> (key: String?, displayName: String)? in
            let rawName = groupKey.flatMap { snapshotIndex.antigravityGroupNames[$0] } ?? groupKey
            guard showPartner || !AntigravityUsage.isPartnerGroupName(rawName) else { return nil }
            let display = rawName.map(AntigravityUsage.displayGroupName) ?? Provider.antigravity.displayName
            return (key: groupKey, displayName: display)
        }
        if let liveKeys {
            return ordered.filter { item in item.key.map { liveKeys.contains($0) } ?? false }
        }
        return ordered
    }

    func antigravityWindows(for groupKey: String?) -> [WindowKind] {
        let windows = snapshotIndex.antigravityWindowsByGroup[groupKey] ?? []
        guard let liveBuckets = liveAntigravityBuckets else { return windows }
        return windows.filter { liveBuckets.contains(AntigravityUsage.BucketKey(groupKey: groupKey, windowKind: $0)) }
    }

    func mostUrgentAntigravityGroupKey(for window: WindowKind, visibleOnly: Bool = true) -> String? {
        let groups = visibleOnly
            ? visibleAntigravityGroups.map(\.key)
            : snapshotIndex.antigravityGroupOrder
        var best: (key: String?, forecast: ForecastResult)?
        for groupKey in groups {
            guard let f = antigravityGroupForecasts[AntigravityUsage.BucketKey(groupKey: groupKey, windowKind: window)] else { continue }
            if best.map({ Self.isMoreUrgent(f, than: $0.forecast) }) ?? true {
                best = (groupKey, f)
            }
        }
        return best?.key ?? groups.first ?? nil
    }

    func activeAntigravityGroupKey(for window: WindowKind) -> String? {
        let visible = visibleAntigravityGroups
        if !settings.focusAuto, let pinned = settings.focusedAntigravityGroup,
           visible.contains(where: { $0.key == pinned }),
           antigravityGroupForecasts[AntigravityUsage.BucketKey(groupKey: pinned, windowKind: window)] != nil {
            return pinned
        }
        return mostUrgentAntigravityGroupKey(for: window, visibleOnly: true) ?? visible.first?.key
    }

    func antigravityForecast(groupKey: String?, window: WindowKind) -> ForecastResult? {
        antigravityGroupForecasts[AntigravityUsage.BucketKey(groupKey: groupKey, windowKind: window)]
    }

    func antigravityForecast(groupName: String, window: AntigravityUsage.Bucket.Window) -> ForecastResult? {
        antigravityGroupForecasts[AntigravityUsage.BucketKey(groupName: groupName, window: window)]
    }

    func antigravitySeries(groupKey: String?, window: WindowKind) -> [UsageSnapshot] {
        let bucketKey = AntigravityUsage.BucketKey(groupKey: groupKey, windowKind: window)
        if let liveBuckets = liveAntigravityBuckets, !liveBuckets.contains(bucketKey) {
            return []
        }
        return snapshotIndex.antigravitySeriesByKey[bucketKey] ?? []
    }

    func antigravityPace(groupKey: String?) -> PaceResult? {
        antigravityGroupPaces[groupKey]
    }

    var antigravityAllForecasts: [ForecastResult] {
        Array(antigravityGroupForecasts.values)
    }

    func activeAntigravityMenuForecasts(at now: Date = Date()) -> [ForecastResult] {
        if settings.demoMode {
            return antigravityGroupForecasts.values.filter { $0.status != .noData }
        }
        if case .current(let groups) = antigravityUsage {
            return groups.flatMap { group in
                group.buckets.compactMap { bucket -> ForecastResult? in
                    guard bucket.isCurrent(at: now) else { return nil }
                    let key = AntigravityUsage.BucketKey(groupName: group.name, window: bucket.window)
                    guard let forecast = antigravityGroupForecasts[key], forecast.status != .noData else { return nil }
                    return forecast
                }
            }
        }
        return hasAntigravityReader ? [] : antigravityGroupForecasts.values.filter { $0.status != .noData }
    }

    var globalStatus: ForecastStatus {
        let statuses = forecasts.values.map(\.status)
        return statuses.max { $0.severity < $1.severity } ?? .noData
    }

    var dashboardForecastProviders: [Provider] {
        settings.dashboardProviders.compactMap(\.forecastProvider)
    }

    /// Resolve the visible focus without overwriting a manual choice hidden by Display settings.
    var dashboardForecastFocus: (provider: Provider, window: WindowKind)? {
        let providers = dashboardForecastProviders
        guard let first = providers.first else { return nil }
        let series = availableSeries
        let chosen = settings.focusedProvider
        if !providers.contains(chosen), settings.focusAuto, let urgent = mostUrgentSeries() {
            return urgent
        }
        let provider = providers.contains(chosen) ? chosen
            : providers.first { candidate in series.contains { $0.0 == candidate } } ?? first
        return (provider, preferredForecastWindow(series.filter { $0.0 == provider }.map { $0.1 }))
    }

    /// The window most worth watching right now: anything already limited, then
    /// whatever runs out soonest before reset, then worst status / least left.
    /// Returns nil when nothing is noteworthy (keeps the current focus).
    func mostUrgentSeries() -> (Provider, WindowKind)? {
        let candidates = availableSeries.compactMap { pair -> (Provider, WindowKind, Double)? in
            // Don't let unreliable signals hijack the chart: a genuinely pooled
            // team seat (no per-user tier) can't be forecast, and no-data windows
            // aren't a real risk. They still show in the gauges; they just won't
            // auto-focus. A team seat WITH a per-user tier IS eligible.
            if pair.0 == .claude, !ClaudeOAuthUsage.forecastsReliable { return nil }
            guard let f = forecast(pair.0, pair.1) else { return nil }
            if f.status == .limited { return (pair.0, pair.1, -.infinity) }
            guard let out = f.runOutAt else { return nil }
            return (pair.0, pair.1, out.timeIntervalSinceReferenceDate)
        }
        guard let best = candidates.min(by: { $0.2 < $1.2 }) else { return nil }
        return (best.0, best.1)
    }

    /// Quota windows offered by the dashboard's focus picker.
    var availableSeries: [(Provider, WindowKind)] {
        let visible = Set(dashboardForecastProviders)
        return snapshotIndex.allAvailableSeries.filter { pair in
            guard visible.contains(pair.0) else { return false }
            if pair.0 == .antigravity {
                return visibleAntigravityGroups.contains {
                    antigravityForecast(groupKey: $0.key, window: pair.1) != nil
                        || !antigravitySeries(groupKey: $0.key, window: pair.1).isEmpty
                }
            }
            return true
        }
    }

    // MARK: - Mutations

    func setDemoMode(_ on: Bool) {
        settings.demoMode = on
        startProviders()
        refresh()
    }

    func toggleProvider(_ provider: Provider, enabled: Bool) {
        if enabled { settings.enabledProviders.insert(provider) }
        else { settings.enabledProviders.remove(provider) }
        ensureEnabledFocus()
        startProviders()
        if servicesEnabled { scanUsageHistory() }
        refresh()
    }

    /// A pinned provider cannot remain selected after it has been disabled.
    private func ensureEnabledFocus() {
        guard !settings.enabledProviders.contains(settings.focusedProvider),
              let replacement = sortedEnabledProviders.first else { return }
        let windows = availableSeries.filter { $0.0 == replacement }.map { $0.1 }
        settings.focusedProvider = replacement
        if !windows.contains(settings.focusedWindow) {
            settings.focusedWindow = windows.first { $0 == .sevenDay || $0 == .weekly }
                ?? windows.first ?? .fiveHour
        }
    }

    private func preferredForecastWindow(_ windows: [WindowKind]) -> WindowKind {
        let preferred = settings.focusedWindow
        if windows.contains(preferred) { return preferred }
        return windows.first { $0 == .sevenDay || $0 == .weekly } ?? windows.first ?? preferred
    }

    /// Switch the dashboard's focused provider and use its actual quota window.
    func setFocusedProvider(_ p: Provider) {
        guard dashboardForecastProviders.contains(p) else { return }
        var updated = settings
        updated.focusAuto = false
        updated.focusedProvider = p
        updated.focusedWindow = preferredForecastWindow(availableSeries.filter { $0.0 == p }.map { $0.1 })
        if p == .antigravity {
            let visible = visibleAntigravityGroups
            if updated.focusedAntigravityGroup == nil
                || !visible.contains(where: { $0.key == updated.focusedAntigravityGroup }) {
                updated.focusedAntigravityGroup = mostUrgentAntigravityGroupKey(for: updated.focusedWindow, visibleOnly: true)
                    ?? visible.first?.key
            }
        }
        settings = updated
    }

    func setFocusedAntigravityGroup(_ groupKey: String?, window: WindowKind? = nil) {
        guard dashboardForecastProviders.contains(.antigravity) else { return }
        var updated = settings
        updated.focusAuto = false
        updated.focusedProvider = .antigravity
        let windows = antigravityWindows(for: groupKey)
        if let window, windows.contains(window) {
            updated.focusedWindow = window
        } else if !windows.contains(updated.focusedWindow) {
            updated.focusedWindow = windows.first { $0 == .sevenDay || $0 == .weekly }
                ?? windows.first ?? updated.focusedWindow
        }
        updated.focusedAntigravityGroup = groupKey
        settings = updated
    }

    func setBasis(_ basis: ForecastBasis) {
        guard settings.forecastBasis != basis else { return }
        settings.forecastBasis = basis              // instant: pill slides, selection updates
        DispatchQueue.main.async { [weak self] in self?.refresh() }   // recompute a tick later
    }

    /// Debounced, off-main settings persistence: coalesces rapid changes and
    /// never blocks the UI on disk I/O.
    private func scheduleSettingsSave() {
        guard servicesEnabled, !CommandLine.arguments.contains("--onboarding-preview") else { return }
        var snapshot = settings
        // The --demo capture flag forces demo on transiently; never let it leak
        // into the user's saved settings.
        if CommandLine.arguments.contains("--demo") { snapshot.demoMode = false }
        settingsStore.scheduleSave(snapshot)
    }

    func flushPendingSettings() -> Bool {
        settingsStore.flushPending()
    }

    func setNotifications(_ on: Bool) {
        settings.notificationsEnabled = on
        if on { NotificationManager.shared.requestAuthorizationIfNeeded() }
        refresh()
    }

    func setNotifyOnReset(_ on: Bool) {
        settings.notifyOnReset = on
        refresh()
    }

    func setStartAtLogin(_ on: Bool) {
        let effective = LoginItemManager.setEnabled(on)
        settings.startAtLogin = effective
    }

    var startAtLoginEffective: Bool { LoginItemManager.isEnabled }

    @discardableResult
    func resetLocalHistory() -> Bool {
        guard !settings.demoMode else { return false }
        liveProviders.values.forEach { $0.prepareForHistoryReset() }
        antigravityGeneration = UUID()
        antigravityTask?.cancel()
        antigravityTask = nil
        antigravityCheckedAt = nil
        // Drain earlier computation before clearing the derived stores, and discard
        // any result already queued for publication by that computation.
        if refreshRunning { refreshPending = true }
        let cleared = computeQueue.sync {
            let results = [snapshotStore.reset(), accountRegistry.reset(),
                           ForecastLedger.reset(), ForecastCalibration.reset(),
                           ClaudeEffortCalibration.reset(), ClaudeEstimator.reset()]
            return results.allSatisfy { $0 }
        }
        if cleared { otherAccounts = [] }
        liveProviders.values.forEach { $0.refreshAfterHistoryReset() }
        if settings.showAntigravityUsage { refreshAntigravityUsage(force: true) }
        refresh()
        return cleared
    }

    /// Export history to CSV and reveal it in Finder. Returns the file URL.
    @discardableResult
    func exportCSV() -> URL? {
        guard !settings.demoMode, let url = snapshotStore.exportCSV() else { return nil }
        NSWorkspace.shared.activateFileViewerSelecting([url])
        return url
    }

    func completeOnboarding() {
        settings.hasOnboarded = true
        guard servicesEnabled else { return }
        // Provider probes start before onboarding is visible. A new user may
        // install or sign in to Codex while reading this screen, so run the
        // connection check and provider lifecycle once more when they finish.
        refreshConnections()
        startProviders()
        refresh()
    }

    /// Redacted, copy-pasteable diagnostics summary.
    func diagnosticsText() -> String {
        var lines = ["ReserveGauge diagnostics", "mode: \(settings.demoMode ? "demo" : "live")"]
        if let last = lastRefresh { lines.append("last update: \(last)") }
        for p in sortedEnabledProviders {
            if let h = providerHealth[p] {
                lines.append("\(p.displayName): \(h.state.rawValue) — \(h.detail)")
            } else {
                lines.append("\(p.displayName): \(settings.demoMode ? "demo" : "idle")")
            }
            if let f = primaryForecast(p) {
                lines.append("  5h: used \(NumberFormatting.percent(f.currentUsedPercent)), status \(f.status.pillLabel), burn \(NumberFormatting.ratePerHour(f.burnRatePercentPerHour))")
            }
        }
        lines.append("codex in PATH: \(codexAvailable ? "yes" : "no")")
        lines.append("claude bridge: \(claudeBridgeState.state)")
        if let err = AppLogger.shared.lastError { lines.append("last error: \(err)") }
        return AppLogger.redact(lines.joined(separator: "\n"))
    }

    func copyDiagnostics() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(diagnosticsText(), forType: .string)
    }

    // MARK: - Claude bridge

    func installClaudeBridge() -> String {
        let outcome = ClaudeStatusLineBridgeInstaller.install()
        if case .error = outcome.status.state { return outcome.message }
        settings.previousClaudeStatusLineCommand = outcome.status.previousCommand
        settings.claudeBridgeInstalled = true
        return outcome.message
    }

    func repairClaudeBridge() -> String {
        ClaudeStatusLineBridgeInstaller.repair().message
    }

    func uninstallClaudeBridge() -> String {
        let outcome = ClaudeStatusLineBridgeInstaller.uninstall()
        guard case .notInstalled = outcome.status.state else { return outcome.message }
        settings.previousClaudeStatusLineCommand = nil
        settings.claudeBridgeInstalled = false
        return outcome.message
    }

    var claudeBridgeState: ClaudeBridgeStatus { ClaudeStatusLineBridgeInstaller.currentStatus() }
    var codexAvailable: Bool { CodexProcessManager.codexPath() != nil }

    // MARK: - Meter display (reserve vs used)

    /// Format a used-% as the chosen meter value (remaining when in reserve mode).
    /// `allowNegative` lets a projection over the cap read as e.g. "-8%" (8% past
    /// the limit) instead of clamping to 0, so easing off visibly improves it.
    func meter(_ usedPercent: Double?, allowNegative: Bool = false) -> String {
        guard let usedPercent else { return "—" }
        let raw = settings.showRemaining ? (100 - usedPercent) : usedPercent
        return NumberFormatting.percent(allowNegative ? raw : max(0, raw))
    }

    /// The meter value (number only, clamped) for bars/markers.
    func meterValue(_ usedPercent: Double) -> Double {
        settings.showRemaining ? max(0, 100 - usedPercent) : usedPercent
    }

    /// Noun for the metric, e.g. "left" / "used".
    var meterNoun: String { settings.showRemaining ? "left" : "used" }

    // MARK: - Usage history

    func dailyUsage(_ provider: Provider, days: Int = 7) -> [(day: String, tokens: Int)] {
        if settings.demoMode { return DemoProvider.dailySeries(provider, days: days) }
        return usageHistory.recentSeries(provider, days: days)
    }

    func avgDailyTokens(_ provider: Provider) -> Double {
        if settings.demoMode {
            let s = DemoProvider.dailySeries(provider, days: 7)
            return Double(s.reduce(0) { $0 + $1.tokens }) / Double(max(1, s.count))
        }
        return usageHistory.averageDailyTokens(provider)
    }

    @Published private var liveClaudeResetGrants: [ClaudeResetGrant] = []
    var claudeResetGrants: [ClaudeResetGrant] {
        guard !settings.demoMode, settings.enabledProviders.contains(.claude),
              let provider = liveProviders[.claude] as? ClaudeProvider else { return [] }
        let now = Date()
        let grants = provider.resetGrants.filter { ($0.expiresAt ?? .distantFuture) > now }
        return grants == liveClaudeResetGrants ? grants : []
    }

    /// Latest Claude overage (extra-usage) spend from the OAuth endpoint.
    @Published private var liveClaudeExtraUsage: ClaudeExtraUsage?
    var claudeExtraUsage: ClaudeExtraUsage? {
        guard !settings.demoMode, settings.enabledProviders.contains(.claude),
              let provider = liveProviders[.claude] as? ClaudeProvider else { return nil }
        // Identity can change between computes; never keep an old account's money visible.
        return provider.extraUsage == liveClaudeExtraUsage ? liveClaudeExtraUsage : nil
    }

    /// True when we have enough history to show token-based usage for a provider.
    func hasUsageHistory(_ provider: Provider) -> Bool {
        usageHistory.recentSeries(provider, days: 7).contains { $0.tokens > 0 }
    }

    /// Only visible providers with actual local token history supply charts.
    var dashboardHistoryProviders: [Provider] {
        dashboardForecastProviders.filter { hasUsageHistory($0) }
    }

    /// Week-over-week trend: this rolling week's tokens, % change vs the prior
    /// week (nil if no prior data), and up to 4 weekly buckets for a sparkline.
    func weekTrend(_ provider: Provider) -> (thisWeek: Int, deltaPct: Double?, weeks: [Int]) {
        let weeks = usageHistory.weeklyTotals(provider, weeks: 4)
        guard let thisWeek = weeks.last else { return (0, nil, []) }
        let prior = weeks.count >= 2 ? weeks[weeks.count - 2] : 0
        // Only show a % when last week is a real baseline — a near-empty prior
        // week (just-started history) would yield a meaningless +14000%.
        let comparable = prior >= 100_000 && Double(prior) >= Double(thisWeek) * 0.05
        let delta = comparable ? (Double(thisWeek - prior) / Double(prior)) * 100 : nil
        return (thisWeek, delta, weeks)
    }

    /// Estimated spend over the last 7 days for a provider, formatted.
    func spendThisWeek(_ provider: Provider) -> String {
        if settings.demoMode {
            return NumberFormatting.money(provider == .codex ? 11 : 23, gbp: settings.currencyGBP)
        }
        let usd = usageHistory.costUSD(provider, since: Date().addingTimeInterval(-7 * 86_400))
        return NumberFormatting.money(usd, gbp: settings.currencyGBP)
    }

    var spendThisWeekTotal: String {
        if settings.demoMode { return NumberFormatting.money(34, gbp: settings.currencyGBP) }
        let cutoff = Date().addingTimeInterval(-7 * 86_400)
        let usd = sortedEnabledProviders.reduce(0.0) { $0 + usageHistory.costUSD($1, since: cutoff) }
        return NumberFormatting.money(usd, gbp: settings.currencyGBP)
    }

    /// Estimated spend so far today, across dashboard providers.
    var spendTodayTotal: String {
        if settings.demoMode { return NumberFormatting.money(4, gbp: settings.currencyGBP) }
        let usd = dashboardForecastProviders.reduce(0.0) { $0 + usageHistory.costTodayUSD($1) }
        return NumberFormatting.money(usd, gbp: settings.currencyGBP)
    }

    /// Estimated spend over the last 30 days, across dashboard providers.
    var spendLast30DaysTotal: String {
        if settings.demoMode { return NumberFormatting.money(146, gbp: settings.currencyGBP) }
        let cutoff = Date().addingTimeInterval(-30 * 86_400)
        let usd = dashboardForecastProviders.reduce(0.0) { $0 + usageHistory.costUSD($1, since: cutoff) }
        return NumberFormatting.money(usd, gbp: settings.currencyGBP)
    }

    /// When this provider's quota was last read (latest snapshot across windows).
    func quotaUpdatedAt(_ provider: Provider) -> Date? {
        [WindowKind.fiveHour, .sevenDay, .weekly, .monthly]
            .compactMap { latestSnapshot(provider, $0)?.timestamp }
            .max()
    }

    func antigravityFreshnessLabel(at now: Date = Date()) -> String {
        if settings.demoMode { return "demo" }
        switch antigravityDashboardUsage {
        case .loading: return "checking"
        case .unavailable: return "unavailable"
        case .current(let groups):
            guard groups.contains(where: { group in group.buckets.contains { $0.isCurrent(at: now) } }),
                  let fetchedAt = antigravityReading.fetchedAt else { return "awaiting refresh" }
            let age = now.timeIntervalSince(fetchedAt)
            return age < 360 ? "live" : "as of \(TimeFormatting.countdown(age)) ago"
        }
    }

    /// Freshness label: "demo", "live", or "as of 12m ago".
    func freshnessLabel(_ provider: Provider) -> String? {
        if settings.demoMode { return "demo" }
        if quotaUnavailableReasons[provider] != nil { return nil }

        // A provider whose fetch is failing is showing its last good reading,
        // not the current one. Say so, whatever the reading's age.
        let erroring = providerHealth[provider]?.state == .error

        if provider != .claude {
            guard let latest = snapshotIndex.latestByProvider[provider] else { return nil }
            let age = Date().timeIntervalSince(latest.timestamp)
            let ago = "as of \(TimeFormatting.countdown(age)) ago"
            if erroring { return "stale · \(ago)" }
            // Codex polls every minute; Antigravity every 5 minutes; Grok and Copilot every 30 minutes.
            let liveWindow: TimeInterval = switch provider {
            case .codex: 120
            case .antigravity: 360
            default: 35 * 60
            }
            return age < liveWindow ? "live" : ago
        }

        // Claude: judge by the freshest REAL reading (status line or OAuth)
        // rather than the always-"now" transcript estimate, so an active session
        // reads "live" (not "estimated") and a recent-but-not-this-minute
        // reading reads "synced Xm ago" instead of being thrown away.
        guard let live = snapshotIndex.latestClaudeLive else {
            // Never received a real reading; pure estimate.
            return snapshotIndex.hasClaudeSnapshot ? "estimated" : nil
        }
        let age = Date().timeIntervalSince(live.timestamp)
        if erroring { return "stale · synced \(TimeFormatting.countdown(age)) ago" }
        if age < ClaudeEstimator.staleAfter { return "live" }
        return "synced \(TimeFormatting.countdown(age)) ago"
    }

    /// Busiest local-hour window across visible dashboard providers, formatted "14:00–18:00".
    var peakUsageWindowLabel: String? {
        guard let w = usageHistory.peakWindow(providers: Set(dashboardForecastProviders)) else { return nil }
        return String(format: "%02d:00–%02d:00", w.start, w.end % 24)
    }

}
