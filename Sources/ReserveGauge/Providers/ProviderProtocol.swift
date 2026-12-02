import Foundation

/// Health of a provider integration, surfaced in diagnostics.
struct ProviderHealth: Hashable {
    enum State: String { case connected, idle, unavailable, error, demo }
    var state: State
    var detail: String
    var lastUpdate: Date?
    var lastError: String?
}

/// Whether a provider's credential is present, and if not, the one concrete
/// step to fix it. Shown in onboarding and Settings so a new user always knows
/// how to connect. Computed off-main (some probes read files or run `gh`).
struct ProviderConnection: Equatable {
    var connected: Bool
    /// What to do when not connected (empty when connected).
    var hint: String
}

/// A source of usage snapshots. Live providers (Codex, Claude) and the
/// DemoProvider all conform, so the UI never depends on a specific backend.
protocol UsageProvider: AnyObject {
    var provider: Provider { get }
    var isAvailable: Bool { get }
    var health: ProviderHealth { get }
    /// A successful provider response says this account has no allowance to gauge.
    var unavailableQuotaReason: String? { get }

    /// Pull the latest known snapshots (may be empty).
    func currentSnapshots() -> [UsageSnapshot]

    /// Begin emitting updates. The callback is invoked on new snapshots.
    func start(onUpdate: @escaping ([UsageSnapshot]) -> Void)
    func stop()

    /// Recheck an initially missing credential without restarting other providers.
    func refreshAvailability()
    func prepareForHistoryReset()
    func refreshAfterHistoryReset()
}

extension UsageProvider {
    var unavailableQuotaReason: String? { nil }
    func start(onUpdate: @escaping ([UsageSnapshot]) -> Void) {}
    func stop() {}
    func refreshAvailability() {}
    func prepareForHistoryReset() {}
    func refreshAfterHistoryReset() {}
}

/// Shared cadence for the monthly quota APIs. A first failure recovers quickly;
/// prolonged outages return to the normal 30-minute request interval.
struct MonthlyQuotaPollSchedule {
    private static let retryMinutes = [1, 2, 5, 15, 30]
    private var lastAttempt: Date?
    private var failures = 0

    func isDue(at now: Date) -> Bool {
        guard let lastAttempt else { return true }
        let minutes = failures == 0 ? 30 : Self.retryMinutes[failures - 1]
        return now.timeIntervalSince(lastAttempt) >= Double(minutes * 60)
    }

    mutating func attempted(at date: Date) { lastAttempt = date }
    mutating func succeeded() { failures = 0 }
    mutating func failed() { failures = min(failures + 1, Self.retryMinutes.count) }
}
