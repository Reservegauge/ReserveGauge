import Foundation

/// Live Codex provider. Spawns the app-server, polls rate limits, and emits
/// snapshots. Falls back to "unavailable" health when codex is not installed.
final class CodexProvider: UsageProvider {
    let provider: Provider = .codex

    private let accountKey: () -> String?
    private let readConfig: () -> CodexConfig
    private let store: SnapshotStore
    private let manager = CodexProcessManager()
    private lazy var client = CodexAppServerClient(manager: manager)
    private var active = false
    private var generation = UUID()
    private var timer: Timer?
    private var onUpdate: (([UsageSnapshot]) -> Void)?
    private var sessionAccountKey: String?
    private var lastIngestAt = Date()
    private var lastRestartAt = Date.distantPast
    /// No successful ingest for this long -> assume the app-server is wedged
    /// (dead process, invalidated auth token, protocol drift) and respawn it.
    /// A fresh process re-reads auth.json, which recovers token invalidation.
    private let staleAfter: TimeInterval = 600
    private let restartCooldown: TimeInterval = 600

    private(set) var health = ProviderHealth(state: .idle, detail: "Not started", lastUpdate: nil, lastError: nil)

    var isAvailable: Bool { CodexProcessManager.codexPath() != nil }

    init(store: SnapshotStore, accountKey: @escaping () -> String? = { CodexAccount.current()?.key },
         readConfig: @escaping () -> CodexConfig = CodexConfigReader.read) {
        self.accountKey = accountKey
        self.readConfig = readConfig
        self.store = store
    }

    func currentSnapshots() -> [UsageSnapshot] {
        var result: [UsageSnapshot] = []
        for window in WindowKind.allCases {
            if let s = store.latest(provider: .codex, window: window) { result.append(s) }
        }
        return result
    }

    func start(onUpdate: @escaping ([UsageSnapshot]) -> Void) {
        self.onUpdate = onUpdate
        guard !active else { return }
        active = true
        generation = UUID()
        let startedGeneration = generation
        refreshMetadata()
        guard isAvailable else {
            active = false
            health = ProviderHealth(state: .unavailable, detail: "codex not found in PATH", lastUpdate: nil, lastError: nil)
            return
        }

        client.onRateLimits = { [weak self] payload in
            self?.ingest(payload, generation: startedGeneration)
        }
        client.onLoginCompleted = { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.active, self.generation == startedGeneration else { return }
                self.refreshMetadata()
                if self.accountKey() != self.sessionAccountKey { _ = self.startClient() }
                else { self.client.requestRateLimits() }
            }
        }
        client.onRateLimitsError = { [weak self] message in
            AppLogger.shared.warn("codex rate-limits error: \(message)")
            DispatchQueue.main.async {
                guard let self, self.active, self.generation == startedGeneration else { return }
                self.health = ProviderHealth(state: .error, detail: "app-server error", lastUpdate: nil, lastError: message)
                self.restartIfDue(reason: "rate-limits error")
                self.onUpdate?([])
            }
        }
        manager.onTerminate = { [weak self] in
            AppLogger.shared.warn("codex app-server exited")
            DispatchQueue.main.async {
                guard let self, self.active, self.generation == startedGeneration else { return }
                self.health = ProviderHealth(state: .error, detail: "app-server exited", lastUpdate: nil, lastError: nil)
                self.restartIfDue(reason: "process exit")
            }
        }

        if startClient() {
            health = ProviderHealth(state: .connected, detail: "app-server running", lastUpdate: nil, lastError: nil)
            lastIngestAt = Date()
            client.requestAccount()
            client.requestRateLimits()
            let t = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
                guard let self, self.active, self.generation == startedGeneration else { return }
                self.refreshMetadata()
                if self.accountKey() != self.sessionAccountKey {
                    _ = self.startClient()
                }
                if Date().timeIntervalSince(self.lastIngestAt) > self.staleAfter {
                    self.restartIfDue(reason: "no data for \(Int(self.staleAfter / 60)) min")
                }
                self.client.requestRateLimits()
            }
            t.tolerance = 10            // coalesce the wakeup (battery)
            RunLoop.main.add(t, forMode: .common)
            timer = t
        } else {
            active = false
            health = ProviderHealth(state: .error, detail: "failed to start app-server", lastUpdate: nil, lastError: AppLogger.shared.lastError)
        }
    }

    private func refreshMetadata() {
        DispatchQueue.global(qos: .utility).async { _ = CodexSessionReader.latest() }
    }

    private func startClient() -> Bool {
        guard active else { return false }
        // stop() drains delivery under the client lock before changing provenance.
        client.stop()
        sessionAccountKey = accountKey()
        return client.start()
    }

    /// Respawn the app-server, at most once per cooldown window.
    private func restartIfDue(reason: String) {
        guard active, Date().timeIntervalSince(lastRestartAt) >= restartCooldown else { return }
        lastRestartAt = Date()
        AppLogger.shared.info("restarting codex app-server (\(reason))")
        if startClient() {
            health = ProviderHealth(state: .connected, detail: "app-server restarted", lastUpdate: nil, lastError: nil)
            lastIngestAt = Date()
        } else {
            health = ProviderHealth(state: .error, detail: "failed to restart app-server", lastUpdate: nil, lastError: AppLogger.shared.lastError)
        }
    }

    func prepareForHistoryReset() { client.pauseQuotaForHistoryReset() }

    func refreshAfterHistoryReset() { client.resumeQuotaAfterHistoryReset() }

    func stop() {
        active = false
        generation = UUID()
        onUpdate = nil
        timer?.invalidate(); timer = nil
        client.stop()
    }

    /// Authentication can change before the timer or login callback restarts the
    /// process. Do not label that response with the previous process identity.
    private func canRecordQuota(generation: UUID) -> Bool {
        guard let current = accountKey(), current == sessionAccountKey else {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active, self.generation == generation else { return }
                guard let current = self.accountKey() else {
                    self.health = ProviderHealth(state: .unavailable, detail: "Codex account unavailable", lastUpdate: nil, lastError: nil)
                    self.onUpdate?([])
                    return
                }
                // Several old responses may enqueue recovery. The first restart
                // binds the new account; subsequent queued requests are no-ops.
                if current != self.sessionAccountKey { _ = self.startClient() }
            }
            return false
        }
        return true
    }

    private func ingest(_ payload: CodexRateLimitsPayload, generation: UUID) {
        guard canRecordQuota(generation: generation) else { return }
        let now = Date()
        let readings = payload.allBuckets.flatMap { CodexParsing.snapshots(from: $0, now: now) }
        guard !readings.isEmpty else {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active, self.generation == generation else { return }
                self.health = ProviderHealth(state: .error, detail: "Account quota unavailable", lastUpdate: nil, lastError: "No account quota in this reading.")
                self.onUpdate?([])
            }
            return
        }
        let hasFiveHour = payload.hasFiveHourLimit
        let availabilityChanged = hasFiveHour.map { present in
            guard let key = sessionAccountKey else { return false }
            return UsageSnapshot.latestCodexFiveHourEvidence(in: store.all(), accountKey: key)?.codexHasFiveHourLimit != present
        } ?? false
        let config = readConfig()
        // The live session reflects in-session model/effort overrides that
        // config.toml doesn't (e.g. effort bumped to "high"); prefer it.
        let live = CodexSessionReader.cachedLatest
        var emitted: [UsageSnapshot] = []
        for var snap in readings {
            snap.accountKey = sessionAccountKey
            snap.codexHasFiveHourLimit = hasFiveHour
            // Enrich with display fields: live session first, config fallback.
            snap.modelId = live?.model ?? config.model
            snap.modelDisplayName = live?.model ?? config.model
            snap.effortLevel = live != nil ? live?.effort : config.modelReasoningEffort
            snap.speedMode = config.resolvedSpeedMode(model: snap.modelId, serviceTier: live?.serviceTier)
            snap.metadataSource = live.map { $0.isMixed ? "codex.turn-context.mixed" : "codex.turn-context" } ?? "codex.config"
            if let live, !live.isMixed, live.serviceTier == nil, snap.speedMode != nil {
                snap.metadataSource = "codex.turn-context.configured-speed"
            }
            snap.metadataAt = live?.capturedAt
            // Dedupe: the rate-limits poll fires every 60s, but usage rarely
            // changes between polls. Write only on a real change (usage, reset,
            // model or effort) or as a >=5 min freshness heartbeat — otherwise
            // the append-only store fills with thousands of identical rows/day.
            let prev = store.latest(provider: .codex, window: snap.windowKind)
            let stale = prev.map { snap.timestamp.timeIntervalSince($0.timestamp) >= 300 } ?? true
            // A partial update does not make unchanged quota values a new reading.
            var comparable = snap
            if hasFiveHour == nil { comparable.codexHasFiveHourLimit = prev?.codexHasFiveHourLimit }
            let changed = prev.map { !$0.sameContent(as: comparable) } ?? true
            guard changed || availabilityChanged || stale else { continue }
            guard canRecordQuota(generation: generation) else { return }
            store.append(snap)
            emitted.append(snap)
        }
        DispatchQueue.main.async { [weak self, emitted] in
            guard let self, self.active, self.generation == generation else { return }
            self.lastIngestAt = now
            if !emitted.isEmpty || self.health.state != .connected {
                self.health = ProviderHealth(state: .connected, detail: "\(readings.count) windows", lastUpdate: now, lastError: nil)
                self.onUpdate?(emitted)
            }
        }
    }
}
