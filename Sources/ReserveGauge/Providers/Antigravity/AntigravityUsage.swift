import Foundation

enum AntigravityUsage: Equatable, Sendable {
    case loading
    case unavailable(String)
    case current([Group])

    struct Group: Equatable, Identifiable, Sendable {
        let name: String
        let buckets: [Bucket]
        var id: String { name }

        fileprivate var isPartnerModels: Bool {
            name.caseInsensitiveCompare("Claude and GPT models") == .orderedSame
        }

        var displayName: String {
            isPartnerModels ? "Claude and GPT in Antigravity" : name
        }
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

    static func read() -> Self {
        let local = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/bin/agy").path
        guard let cli = Shell.which("agy") ?? (FileManager.default.isExecutableFile(atPath: local) ? local : nil) else {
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
