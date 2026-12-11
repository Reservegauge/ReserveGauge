import Foundation

enum AntigravityUsage: Equatable, Sendable {
    static let source = "antigravity.cli"

    struct BucketKey: Hashable, Sendable {
        let groupKey: String?
        let windowKind: WindowKind

        init(groupKey: String?, windowKind: WindowKind) {
            self.groupKey = groupKey
            self.windowKind = windowKind
        }

        init(groupName: String, window: Bucket.Window) {
            self.groupKey = AntigravityUsage.normalizedGroupKey(groupName)
            self.windowKind = window == .fiveHour ? .fiveHour : .weekly
        }
    }

    case loading
    case unavailable(String)
    case current([Group])

    struct Group: Equatable, Identifiable, Sendable {
        let name: String
        let buckets: [Bucket]
        var id: String { name }

        fileprivate var isPartnerModels: Bool {
            AntigravityUsage.isPartnerGroupName(name)
        }

        var displayName: String {
            AntigravityUsage.displayGroupName(name)
        }
    }

    static func normalizedGroupKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func groupKey(for snapshot: UsageSnapshot) -> String? {
        if let name = snapshot.limitName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return normalizedGroupKey(name)
        }
        return snapshot.limitId
    }

    static func limitId(groupName: String, window: Bucket.Window) -> String {
        "antigravity:\(normalizedGroupKey(groupName)):\(window.rawValue)"
    }

    static func isPartnerGroupName(_ name: String?) -> Bool {
        name?.caseInsensitiveCompare("Claude and GPT models") == .orderedSame
    }

    static func displayGroupName(_ name: String) -> String {
        isPartnerGroupName(name) ? "Claude and GPT in Antigravity" : name
    }

    static func shortGroupName(_ name: String) -> String {
        if isPartnerGroupName(name) || name.caseInsensitiveCompare("Claude and GPT in Antigravity") == .orderedSame {
            return "Claude & GPT"
        }
        return displayGroupName(name)
    }

    struct Bucket: Equatable, Identifiable, Sendable {
        let window: Window
        let remaining: Double
        let reset: Date?
        var id: Window { window }

        func isCurrent(at date: Date) -> Bool {
            reset.map { $0 > date } ?? true
        }

        enum Window: String, Decodable, CaseIterable, Sendable {
            case fiveHour = "5h"
            case weekly

            var label: String { self == .fiveHour ? "5h" : "Weekly" }
        }
    }

    private struct Reply: Decodable {
        let status: String
        let num_turns: Int
        let command: Command

        struct Command: Decodable {
            let data: Quota
        }

        struct Quota: Decodable {
            let groups: [QuotaGroup]
        }

        struct QuotaGroup: Decodable {
            let name: String
            let buckets: [QuotaBucket]
        }

        struct QuotaBucket: Decodable {
            let window: String
            let remaining_fraction: Double?
            let reset_time: String?
        }
    }

    static func parse(_ output: String) -> Self {
        guard let reply = try? JSONDecoder().decode(Reply.self, from: Data(output.utf8)),
              reply.status == "SUCCESS", reply.num_turns == 0 else {
            return .unavailable("Couldn’t read quota. Check that you’re signed in to the Antigravity CLI.")
        }

        let iso = ISO8601DateFormatter()
        let fractionalISO = ISO8601DateFormatter()
        fractionalISO.formatOptions.insert(.withFractionalSeconds)
        var groups: [Group] = []
        for rawGroup in reply.command.data.groups {
            let name = rawGroup.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !groups.contains(where: { $0.name == name }) else { continue }
            let buckets = Bucket.Window.allCases.compactMap { window -> Bucket? in
                let matching = rawGroup.buckets.filter { $0.window == window.rawValue }
                guard matching.count == 1, let raw = matching.first, let remaining = raw.remaining_fraction,
                      (0...1).contains(remaining) else { return nil }
                return Bucket(window: window, remaining: remaining,
                    reset: raw.reset_time.flatMap { iso.date(from: $0) ?? fractionalISO.date(from: $0) })
            }
            if !buckets.isEmpty { groups.append(Group(name: name, buckets: buckets)) }
        }
        return groups.isEmpty ? .unavailable("Antigravity reported no quota for this account.") : .current(groups)
    }

    func forDashboard(showPartnerModels: Bool) -> Self {
        guard !showPartnerModels, case .current(let groups) = self else { return self }
        let visible = groups.filter { !$0.isPartnerModels }
        return visible.isEmpty ? .unavailable("No quota reported for visible model groups.") : .current(visible)
    }

    /// The least remaining active allowance across groups for the requested
    /// window. A group with a stale reset cannot supply a menu-bar number.
    func lowestRemaining(in window: Bucket.Window, now: Date = Date()) -> Double? {
        guard case .current(let groups) = self else { return nil }
        return groups.flatMap(\.buckets).filter {
            $0.window == window && $0.isCurrent(at: now)
        }.map(\.remaining).min()
    }

    static func cliPath() -> String? {
        let local = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/bin/agy").path
        return Shell.which("agy") ?? (FileManager.default.isExecutableFile(atPath: local) ? local : nil)
    }

    /// Convert current active Antigravity quota buckets into isolated per-group
    /// snapshots suitable for local history persistence and forecasting.
    static func snapshots(from groups: [Group], at now: Date = Date()) -> [UsageSnapshot] {
        var out: [UsageSnapshot] = []
        for group in groups {
            for bucket in group.buckets where bucket.isCurrent(at: now) {
                let remainingPct = min(100, max(0, bucket.remaining * 100))
                let usedPct = 100 - remainingPct
                let windowKind: WindowKind = bucket.window == .fiveHour ? .fiveHour : .weekly
                out.append(UsageSnapshot(
                    provider: .antigravity,
                    timestamp: now,
                    windowKind: windowKind,
                    usedPercent: usedPct,
                    remainingPercent: remainingPct,
                    resetAt: bucket.reset,
                    windowDurationMins: bucket.window == .fiveHour ? 300 : 10_080,
                    limitId: limitId(groupName: group.name, window: bucket.window),
                    limitName: group.name,
                    source: source,
                    sourceConfidence: .high
                ))
            }
        }
        return out
    }

    static func read() -> Self {
        guard let cli = cliPath() else {
            return .unavailable("Install the Antigravity CLI and sign in to check quota.")
        }
        // Probe the standalone subcommand. Never send /usage as a prompt on older clients.
        guard let help = Shell.run(cli, ["usage", "--help"], timeout: 3),
              help.exitCode == 0,
              (help.stdout + help.stderr).contains("Show account quota usage") else {
            return .unavailable("Update the Antigravity CLI to check quota in ReserveGauge.")
        }
        guard let reply = Shell.run(cli, ["--log-file", "/dev/null", "usage", "--json"], timeout: 12),
              reply.exitCode == 0 else {
            return .unavailable("Couldn’t refresh quota. Check the Antigravity CLI and try again.")
        }
        return parse(reply.stdout)
    }
}

final class AntigravityProvider: UsageProvider {
    let provider: Provider = .antigravity
    var isAvailable: Bool { AntigravityUsage.cliPath() != nil }
    var health = ProviderHealth(state: .idle, detail: "Managed by AppState", lastUpdate: nil, lastError: nil)
    func currentSnapshots() -> [UsageSnapshot] { [] }
}
