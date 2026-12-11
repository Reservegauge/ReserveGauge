import Foundation

/// An AI coding provider tracked by ReserveGauge.
enum Provider: String, Codable, CaseIterable, Identifiable, Hashable {
    case codex
    case claude
    case grok
    case copilot
    case antigravity

    /// Providers offered to new and existing accounts. Older Copilot readings remain decodable.
    static let supported: [Provider] = [.codex, .claude, .grok, .antigravity]

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .codex: return "Codex"
        case .claude: return "Claude Code"
        case .grok: return "Grok"
        case .copilot: return "GitHub Copilot"
        case .antigravity: return "Google Antigravity"
        }
    }

    /// Short token used in the compact menu bar title.
    var shortToken: String {
        switch self {
        case .codex: return "C"
        case .claude: return "Cl"
        case .grok: return "G"
        case .copilot: return "Co"
        case .antigravity: return "Ag"
        }
    }

    /// Short word for how this provider's quota is read.
    var readModeShort: String {
        switch self {
        case .codex: return "live"
        case .claude: return "account"
        case .grok: return "credits"
        case .copilot: return "requests"
        case .antigravity: return "CLI"
        }
    }

    /// One-line explanation of the read mechanism.
    var readModeNote: String {
        switch self {
        case .codex: return "Live from the Codex app-server."
        case .claude: return "Quota syncs from your Claude account (and the terminal status line); usage and cost track continuously from transcripts."
        case .grok: return "Weekly or monthly credits from your grok.com account."
        case .copilot: return "Monthly premium requests from your GitHub Copilot account."
        case .antigravity: return "Account quota read by the Antigravity CLI."
        }
    }
}

/// The kind of quota window a snapshot/forecast refers to.
enum WindowKind: String, Codable, CaseIterable, Hashable {
    case fiveHour
    case sevenDay
    case weekly
    case monthly
    case unknown

    var displayName: String {
        switch self {
        case .fiveHour: return "5h"
        case .sevenDay: return "7d"
        case .weekly: return "Weekly"
        case .monthly: return "Monthly"
        case .unknown: return "Window"
        }
    }

    var longName: String {
        switch self {
        case .fiveHour: return "5-hour range"
        case .sevenDay: return "7-day range"
        case .weekly: return "Weekly range"
        case .monthly: return "Monthly range"
        case .unknown: return "Range"
        }
    }

    /// Classify a window duration (in minutes) reported by a provider.
    static func classify(durationMins: Double) -> WindowKind {
        switch durationMins {
        case 240...360: return .fiveHour          // ~300m
        case 9000...11000: return .sevenDay        // ~10080m
        case 40000...45000: return .monthly        // 28–31 days, including calendar months
        default: return .unknown
        }
    }
}

/// The lookback basis used to compute burn rate for a forecast.
enum ForecastBasis: String, Codable, CaseIterable, Identifiable, Hashable {
    case last30m
    case last1h
    case last3h
    case last6h
    case last24h
    case sinceWindowStart
    case smart

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .last30m: return "30m"
        case .last1h: return "1h"
        case .last3h: return "3h"
        case .last6h: return "6h"
        case .last24h: return "24h"
        case .sinceWindowStart: return "Start"
        case .smart: return "Smart"
        }
    }

    /// Lookback duration in seconds, or nil for adaptive bases.
    var lookbackSeconds: TimeInterval? {
        switch self {
        case .last30m: return 30 * 60
        case .last1h: return 60 * 60
        case .last3h: return 3 * 60 * 60
        case .last6h: return 6 * 60 * 60
        case .last24h: return 24 * 60 * 60
        case .sinceWindowStart, .smart: return nil
        }
    }

    /// Tooltip explaining how this basis forecasts.
    var detail: String {
        switch self {
        case .last30m: return "Projects from your burn over the last 30 minutes — reacts fast to a recent burst."
        case .last1h: return "Projects from your burn over the last hour."
        case .last3h: return "Projects from your burn over the last 3 hours."
        case .last6h: return "Projects from your burn over the last 6 hours — smooths out spikes."
        case .last24h: return "Projects from your burn over the last 24 hours — best for the weekly window; evens out a single heavy day."
        case .sinceWindowStart: return "Projects from your average burn since this window began."
        case .smart: return "Uses the more cautious of your recent usage pattern and sustained recent daily pace for weekly and monthly limits."
        }
    }
}

/// The forecast/health status for a provider+window.
enum ForecastStatus: String, Codable, Hashable {
    case noData
    case safe
    case watch
    case risky
    case limitLikely
    case limited
    case unknown

    var pillLabel: String {
        switch self {
        case .noData: return "No data"
        case .safe: return "On track"
        case .watch: return "Watch"
        case .risky: return "At risk"
        case .limitLikely: return "Limit likely"
        case .limited: return "Limited"
        case .unknown: return "Unknown"
        }
    }

    /// Ordering for "global" status (worst wins).
    var severity: Int {
        switch self {
        case .noData, .unknown: return 0
        case .safe: return 1
        case .watch: return 2
        case .risky: return 3
        case .limitLikely: return 4
        case .limited: return 5
        }
    }
}

/// How confident a forecast is, given available history.
enum SourceConfidence: String, Codable, Hashable {
    case low
    case medium
    case high

    var label: String { rawValue.capitalized }
}

// MARK: - Scenario multipliers

/// Conservative default burn multipliers used for scenario forecasting only.
/// These never feed the main forecast (which already reflects observed burn).
enum ScenarioMultipliers {
    static let claudeEffort: [String: Double] = [
        "low": 0.55,
        "medium": 0.75,
        "high": 1.00,
        "xhigh": 1.30,
        "max": 1.60
    ]

    static let codexEffort: [String: Double] = [
        "minimal": 0.45,
        "low": 0.60,
        "medium": 0.80,
        "high": 1.00,
        "xhigh": 1.30
    ]

    static let codexSpeed: [String: Double] = [
        "standard": 1.00,
        "fast-gpt-5.5": 2.50,
        "fast-gpt-5.4": 2.00,
        "unknown-fast": 2.00
    ]

    static func effortMultiplier(provider: Provider, effort: String?) -> Double? {
        guard let effort = effort?.lowercased() else { return nil }
        switch provider {
        case .claude: return claudeEffort[effort]
        case .codex: return codexEffort[effort]
        case .grok: return nil   // no effort levels for Grok credit billing
        case .copilot: return nil   // no effort levels for Copilot premium requests
        case .antigravity: return nil
        }
    }

    static func speedMultiplier(_ speed: String?) -> Double? {
        guard let speed = speed?.lowercased() else { return nil }
        return codexSpeed[speed]
    }
}
