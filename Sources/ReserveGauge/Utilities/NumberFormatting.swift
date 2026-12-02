import Foundation

enum NumberFormatting {
    /// "42%" — integer percent.
    static func percent(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return "\(Int(value.rounded()))%"
    }

    /// "42.3%" — one decimal, used for pace deltas.
    static func percent1(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.1f%%", value)
    }

    /// Signed pace delta like "+6pp" / "-4pp".
    static func signedPoints(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        let sign = value >= 0 ? "+" : ""
        return "\(sign)\(Int(value.rounded()))pp"
    }

    /// Burn rate like "12%/h".
    static func ratePerHour(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.1f%%/h", value)
    }

    /// Clamp a projection to a sane display range.
    static func clampPercent(_ value: Double) -> Double {
        min(140, max(0, value))
    }

    /// Estimated spend. `usd` in dollars; converts to GBP at a fixed rate.
    static func money(_ usd: Double, gbp: Bool) -> String {
        let value = gbp ? usd * 0.79 : usd
        let symbol = gbp ? "£" : "$"
        if value >= 100 { return symbol + (grouped.string(from: NSNumber(value: value)) ?? String(format: "%.0f", value)) }
        return symbol + String(format: "%.2f", value)
    }

    /// Thousands-separated integer formatter ("9,509").
    private static let grouped: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.groupingSeparator = ","
        f.usesGroupingSeparator = true
        f.maximumFractionDigits = 0
        return f
    }()

    /// Compact token count, e.g. 750M, 1.2B, 63M, 4.5K.
    static func tokens(_ n: Int) -> String {
        let v = Double(n)
        if v >= 1_000_000_000 { return String(format: "%.1fB", v / 1e9) }
        if v >= 1_000_000 { return String(format: "%.0fM", v / 1e6) }
        if v >= 1_000 { return String(format: "%.0fK", v / 1e3) }
        return "\(n)"
    }
}
