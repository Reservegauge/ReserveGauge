import Foundation

/// Live Claude provider. Reads snapshots written by the status-line bridge,
/// watching the NDJSON store for new Claude entries.
final class ClaudeProvider: UsageProvider {
    let provider: Provider = .claude

    private let store: SnapshotStore
    private var timer: Timer?
    private var onUpdate: (([UsageSnapshot]) -> Void)?
    private var lastSeen: Date?
    private var active = false
    private var generation = UUID()

    private let fetchUsage: (@escaping ([UsageSnapshot]) -> Void) -> Void
    private let oauthStatus: () -> ClaudeOAuthUsage.Status?
    private let readExtraUsage: () -> ClaudeExtraUsage?
    private let readResetGrants: () -> [ClaudeResetGrant]
    private let currentSettings: () -> ClaudeEstimator.CurrentSettings?
    private let currentAccountKey: () -> String?
    private var reportedExtraUsage: ClaudeExtraUsage?
    private var usageAccountKey: String?
    private var reportedResetGrants: [ClaudeResetGrant] = []

    var resetGrants: [ClaudeResetGrant] {
        guard active, let key = usageAccountKey, key == currentAccountKey() else { return [] }
        return reportedResetGrants
    }

    var extraUsage: ClaudeExtraUsage? {
        guard active, let key = usageAccountKey, key == currentAccountKey() else { return nil }
        return reportedExtraUsage
    }

    init(store: SnapshotStore,
         fetchUsage: @escaping (@escaping ([UsageSnapshot]) -> Void) -> Void = { ClaudeOAuthUsage.fetch(completion: $0) },
         oauthStatus: @escaping () -> ClaudeOAuthUsage.Status? = { ClaudeOAuthUsage.lastStatus },
         readExtraUsage: @escaping () -> ClaudeExtraUsage? = { ClaudeOAuthUsage.lastExtraUsage },
         readResetGrants: @escaping () -> [ClaudeResetGrant] = { ClaudeOAuthUsage.lastResetGrants },
         currentAccountKey: @escaping () -> String? = { ClaudeOAuthUsage.accountScope.key },
         currentSettings: @escaping () -> ClaudeEstimator.CurrentSettings? = { nil }) {
        self.fetchUsage = fetchUsage
        self.oauthStatus = oauthStatus
        self.readExtraUsage = readExtraUsage
        self.readResetGrants = readResetGrants
        self.currentAccountKey = currentAccountKey
        self.currentSettings = currentSettings
        self.store = store
    }

    var isAvailable: Bool {
        // Live via OAuth credential (Desktop-app users) or the terminal bridge.
        if ClaudeOAuthUsage.credentialExists { return true }
        if case .notInstalled = ClaudeStatusLineBridgeInstaller.currentStatus().state { return false }
        return true
    }

    var health: ProviderHealth {
        Self.resolveHealth(bridge: ClaudeStatusLineBridgeInstaller.currentStatus(),
                           snapshots: currentSnapshots(), oauthStatus: oauthStatus())
    }

    /// OAuth and the status-line bridge are independent real quota sources.
    /// A recent working bridge can cover an OAuth failure; an OAuth-only user
    /// does not need to install a bridge to have a successful connection.
    static func resolveHealth(bridge: ClaudeBridgeStatus, snapshots: [UsageSnapshot],
                              oauthStatus: ClaudeOAuthUsage.Status?, now: Date = Date()) -> ProviderHealth {
        let real = snapshots.filter { ClaudeEstimator.liveSources.contains($0.source) }
        let latest = real.map(\.timestamp).max()
        let bridgeReading = real.filter { $0.source == "claude.statusline" }.map(\.timestamp).max()
        let bridgeInstalled: Bool
        switch bridge.state {
        case .installed, .wrapping: bridgeInstalled = true
        default: bridgeInstalled = false
        }
        if bridgeInstalled, let at = bridgeReading, now.timeIntervalSince(at) >= 0,
           now.timeIntervalSince(at) < ClaudeEstimator.staleAfter {
            return ProviderHealth(state: .connected, detail: "bridge active", lastUpdate: at, lastError: nil)
        }
        if let oauthStatus {
            switch oauthStatus {
            case .ok:
                let at = real.filter { $0.source == ClaudeOAuthUsage.source }.map(\.timestamp).max()
                return ProviderHealth(state: at == nil ? .idle : .connected,
                                      detail: at == nil ? "waiting for account limits" : "account limits received",
                                      lastUpdate: at, lastError: nil)
            case .noCredential:
                // No OAuth credential is required when the terminal bridge is
                // the configured connection. Preserve its waiting/stale state.
                break
            default:
                let detail: String
                switch oauthStatus {
                case .tokenExpired:
                    detail = "Claude sign-in needs renewal. Open Claude Code to refresh it."
                case .httpError(401), .httpError(403):
                    detail = "Claude sign-in expired. Open Claude Code and sign in again."
                default:
                    detail = "Claude limits unavailable. Check your connection and try again."
                }
                return ProviderHealth(state: .error, detail: detail, lastUpdate: latest, lastError: detail)
            }
        }
        switch bridge.state {
        case .installed, .wrapping:
            return ProviderHealth(state: bridgeReading == nil ? .idle : .connected,
                                  detail: bridgeReading == nil ? "bridge installed, awaiting first response" : "bridge active",
                                  lastUpdate: bridgeReading, lastError: nil)
        case .foreign:
            return ProviderHealth(state: .unavailable, detail: "another status line is installed", lastUpdate: latest, lastError: nil)
        case .notInstalled:
            return ProviderHealth(state: .unavailable, detail: "Open Claude Code and sign in, or connect its status line.", lastUpdate: latest, lastError: nil)
        case .error(let e):
            return ProviderHealth(state: .error, detail: e, lastUpdate: latest, lastError: e)
        }
    }

    func currentSnapshots() -> [UsageSnapshot] {
        var result: [UsageSnapshot] = []
        for window in [WindowKind.fiveHour, .sevenDay] {
            if let s = store.latest(provider: .claude, window: window) { result.append(s) }
        }
        return result
    }

    func start(onUpdate: @escaping ([UsageSnapshot]) -> Void) {
        self.onUpdate = onUpdate
        guard !active else { return }
        active = true
        // Poll the store for new bridge-written snapshots (the bridge runs out
        // of process whenever Claude Code renders its status line).
        let t = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.tick()
        }
        t.tolerance = 3             // coalesce the wakeup (battery)
        RunLoop.main.add(t, forMode: .common)
        timer = t
        fetchOAuthUsage()
        checkForUpdates()
    }

    func stop() {
        active = false
        reportedExtraUsage = nil
        reportedResetGrants = []
        usageAccountKey = nil
        // Stopping the timer does not cancel an in-flight read; its generation is invalidated.
        needsPostResetRead = false
        generation = UUID()
        timer?.invalidate(); timer = nil
        onUpdate = nil
    }

    private var fetching = false
    private var needsPostResetRead = false
    private var ticks = 0
    private var lastOAuthTick = -1000
    private var oauthIntervalTicks = 20   // 5 min (15s timer × 20); the usage
                                          // endpoint rate-limits a tighter cadence.

    func refreshAvailability() {
        if case .noCredential = oauthStatus() { fetchOAuthUsage() }
    }

    func refreshAfterHistoryReset() {
        // Completions and resets run on main. Discard a pending pre-reset result
        // and read the current credential again before fetching a replacement.
        lastSeen = nil
        reportedExtraUsage = nil
        reportedResetGrants = []
        usageAccountKey = nil
        if fetching { needsPostResetRead = true; return }
        if case .httpError(429) = oauthStatus() { return }
        fetchOAuthUsage()
    }

    private func tick() {
        guard active else { return }
        ticks += 1
        if ticks - lastOAuthTick >= oauthIntervalTicks {
            lastOAuthTick = ticks
            fetchOAuthUsage()
        }
        checkForUpdates()
    }

    /// Read live quota using Claude Code's current access token.
    private func fetchOAuthUsage() {
        guard active, !fetching else { return }
        fetching = true
        lastOAuthTick = ticks
        let requestGeneration = generation
        fetchUsage { [weak self] snaps in
            guard let self else { return }
            self.fetching = false
            guard self.active else { return }
            // Back off hard when the endpoint rate-limits us (it 429s an
            // aggressive cadence); resume the normal 5-min poll once it recovers.
            if case .httpError(429) = self.oauthStatus() {
                self.oauthIntervalTicks = 60   // ~15 min
            } else {
                self.oauthIntervalTicks = 20   // ~5 min
            }
            // A restart or reset makes this read obsolete. The completed call
            // has now finished the old read, so a new read can begin.
            if self.generation != requestGeneration || self.needsPostResetRead {
                self.needsPostResetRead = false
                self.refreshAfterHistoryReset()
                return
            }
            let previousExtra = self.extraUsage
            let previousGrants = self.resetGrants
            if case .ok = self.oauthStatus(), let key = snaps.first?.accountKey, key == self.currentAccountKey() {
                self.reportedExtraUsage = self.readExtraUsage()
                self.reportedResetGrants = self.readResetGrants()
                self.usageAccountKey = key
            } else {
                self.reportedExtraUsage = nil
                self.reportedResetGrants = []
                self.usageAccountKey = nil
            }
            let accountUsageChanged = self.extraUsage != previousExtra || self.resetGrants != previousGrants
            guard !snaps.isEmpty else { self.onUpdate?([]); return }
            // Dedupe: append only on change, or as a >=5 min freshness heartbeat
            // (keeps the "live" label honest without bloating the store).
            var toWrite: [UsageSnapshot] = []
            let account = self.currentAccountKey()
            let eligible = snaps.filter { $0.accountKey == account }
            guard !eligible.isEmpty else { self.onUpdate?([]); return }
            let settings = self.currentSettings()
            let weekly = self.store.snapshots(provider: .claude, window: .sevenDay)
                .last { $0.accountKey == account && $0.source == ClaudeOAuthUsage.source }
            for reading in eligible {
                let s = ClaudeEstimator.withCurrentSettings(reading, settings: settings,
                                                           now: Date(), forCollection: true)
                let prev = self.store.latest(provider: .claude, window: s.windowKind)
                let changed = prev.map { !$0.sameContent(as: s) || s.restoresClaudeFiveHour(since: $0, weekly: weekly) } ?? true
                let stale = prev.map { s.timestamp.timeIntervalSince($0.timestamp) >= 300 } ?? true
                if changed || stale { toWrite.append(s) }
            }
            guard !toWrite.isEmpty else {
                if accountUsageChanged { self.onUpdate?([]) }
                return
            }
            guard self.currentAccountKey() == account else { self.onUpdate?([]); return }
            self.store.append(toWrite)
            self.checkForUpdates()
            if accountUsageChanged { self.onUpdate?([]) }
        }
    }

    private func checkForUpdates() {
        let snaps = currentSnapshots()
        guard let newest = snaps.map(\.timestamp).max() else { return }
        if lastSeen == nil || newest > lastSeen! {
            lastSeen = newest
            onUpdate?(snaps)
        }
    }
}
