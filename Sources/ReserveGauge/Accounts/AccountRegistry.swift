import Foundation

/// A remembered usage window for an account we've seen (last-known reading).
struct RememberedWindow: Codable, Equatable {
    var windowKind: WindowKind
    var usedPercent: Double
    var resetAt: Date?
}

/// A reset shown for a signed-out account is an expectation based on the last
/// reading, never a live availability claim.
enum RememberedResetState: Equatable {
    case expected(Date)
    case elapsed(Date)
    case unknown
}

extension RememberedWindow {
    func resetState(now: Date = Date()) -> RememberedResetState {
        guard let resetAt else { return .unknown }
        return resetAt > now ? .expected(resetAt) : .elapsed(resetAt)
    }
}

/// An account we've observed while it was signed in. Persisted so its reset
/// countdowns stay visible after you switch to a different account — they can't
/// be live (we hold no token for a signed-out account), so they count down from
/// the last reading.
struct RememberedAccount: Codable, Equatable, Identifiable {
    var provider: Provider
    var accountKey: String
    var label: String
    var windows: [RememberedWindow]
    var lastSeen: Date
    /// Older records were derived from forecasts without account provenance.
    var verifiedObservation: Bool?
    var id: String { "\(provider.rawValue):\(accountKey)" }
}

/// Stores every account's last-known reset windows on disk. Tiny file, rewritten
/// only when the content actually changes (or lastSeen drifts > 6h) to avoid
/// thrashing on every 60s refresh.
final class AccountRegistry {
    private let url: URL
    private var persistedLastSeen: [String: Date] = [:]
    private var accounts: [String: RememberedAccount] = [:]

    init(url: URL = LocalFileStore.baseDirectory.appendingPathComponent("accounts.json")) {
        self.url = url
        load()
    }

    private func load() {
        guard let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([RememberedAccount].self, from: data) else { return }
        for a in list { accounts[a.id] = a; persistedLastSeen[a.id] = a.lastSeen }
    }

    private func save() {
        LocalFileStore.ensureDirectories()
        if let data = try? JSONEncoder().encode(Array(accounts.values)) {
            do {
                try data.write(to: url, options: .atomic)
                persistedLastSeen = accounts.mapValues(\.lastSeen)
            } catch { /* Retain the previous persisted timestamps so a later read retries. */ }
        }
    }

    func record(provider: Provider, accountKey: String, label: String,
                windows: [RememberedWindow], now: Date) {
        let new = RememberedAccount(provider: provider, accountKey: accountKey,
                                    label: label, windows: windows, lastSeen: now, verifiedObservation: true)
        if let old = accounts[new.id] {
            let sameContent = old.label == label && old.windows == windows && old.verifiedObservation == true
            accounts[new.id] = new
            if sameContent, now.timeIntervalSince(persistedLastSeen[new.id] ?? .distantPast) < 6 * 3600 { return }
        } else {
            accounts[new.id] = new
        }
        save()
    }

    /// Only real, account-tagged observations may populate last-known readings.
    func record(provider: Provider, accountKey: String, label: String,
                snapshots: [UsageSnapshot], now: Date) {
        let eligible = snapshots.filter {
            $0.provider == provider && $0.accountKey == accountKey && $0.timestamp <= now
                && now.timeIntervalSince($0.timestamp) <= 600
                && $0.resetAt != nil && $0.sourceConfidence == .high
                && ($0.source == "codex.app-server" || $0.source == "claude.oauth")
                && !($0.provider == .codex && $0.limitId != nil && $0.limitId != "codex")
                && ($0.provider != .claude || (($0.windowKind == .fiveHour || $0.windowKind == .sevenDay)
                    && ($0.limitId == nil || $0.limitId == "claude-" + $0.windowKind.rawValue)))
        }
        let latest = Dictionary(grouping: eligible, by: \.windowKind).compactMapValues {
            $0.max { $0.timestamp < $1.timestamp }
        }
        guard let seen = latest.values.map(\.timestamp).max(), !latest.isEmpty else { return }
        let windows = latest.values.map {
            RememberedWindow(windowKind: $0.windowKind, usedPercent: $0.usedPercent, resetAt: $0.resetAt)
        }.sorted { $0.windowKind.rawValue < $1.windowKind.rawValue }
        record(provider: provider, accountKey: accountKey, label: label, windows: windows, now: seen)
    }

    /// Forget app-owned last-known quota readings, without changing sign-in state.
    func reset() -> Bool {
        do {
            try Data("[]".utf8).write(to: url, options: .atomic)
            accounts = [:]
            persistedLastSeen = [:]
            return true
        } catch { return false }
    }

    /// Forget accounts not seen in `days` so a one-off login doesn't linger.
    func prune(olderThan days: Int, now: Date) {
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        let before = accounts.count
        accounts = accounts.filter { $0.value.lastSeen >= cutoff }
        if accounts.count != before { save() }
    }

    /// Remembered accounts for a provider other than the active one, newest first.
    func inactive(provider: Provider, activeKey: String?) -> [RememberedAccount] {
        accounts.values
            .filter { $0.provider == provider && $0.accountKey != activeKey && $0.verifiedObservation == true }
            .sorted { $0.lastSeen > $1.lastSeen }
    }
}
