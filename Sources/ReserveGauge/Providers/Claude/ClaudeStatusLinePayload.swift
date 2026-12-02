import Foundation

/// Decodable shape of the JSON Claude Code passes to a statusLine command.
/// Every field is optional: rate_limits may be absent before the first API
/// response or on unsupported account types, and five_hour/seven_day are
/// independently optional.
struct ClaudeStatusLinePayload: Decodable {
    struct Model: Decodable {
        var id: String?
        var display_name: String?
    }
    struct Workspace: Decodable {
        var current_dir: String?
        var project_dir: String?
    }
    struct Cost: Decodable {
        var total_cost_usd: Double?
    }
    struct ContextWindow: Decodable {
        var used_percentage: Double?
        var remaining_percentage: Double?
    }
    struct Effort: Decodable {
        var level: String?
    }
    struct Thinking: Decodable {
        var enabled: Bool?
    }
    struct RateWindow: Decodable {
        var used_percentage: Double?
        var resets_at: String?
    }
    struct RateLimits: Decodable {
        var five_hour: RateWindow?
        var seven_day: RateWindow?
    }

    var model: Model?
    var workspace: Workspace?
    var session_id: String?
    var version: String?
    var cost: Cost?
    var context_window: ContextWindow?
    var effort: Effort?
    var thinking: Thinking?
    var rate_limits: RateLimits?
}
