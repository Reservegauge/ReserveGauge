import Foundation

/// Approximate token pricing (USD per 1M tokens) for estimating spend. These
/// are deliberately rough and will drift as providers change prices; all spend
/// figures are labelled as estimates. Cache reads are far cheaper than fresh
/// input, which matters: most logged tokens are cache reads.
enum Pricing {
    struct Rate {
        var input: Double       // $ / 1M fresh input tokens
        var output: Double      // $ / 1M output tokens
        var cacheRead: Double   // $ / 1M cached input tokens
        var cacheWrite: Double  // $ / 1M cache-creation tokens
    }

    static func claudeRate(model: String?) -> Rate {
        let m = (model ?? "").lowercased()
        if m.contains("fable") { return Rate(input: 10, output: 50, cacheRead: 1.0, cacheWrite: 12.5) }
        if m.contains("opus") { return Rate(input: 15, output: 75, cacheRead: 1.5, cacheWrite: 18.75) }
        if m.contains("haiku") { return Rate(input: 0.8, output: 4, cacheRead: 0.08, cacheWrite: 1.0) }
        return Rate(input: 3, output: 15, cacheRead: 0.3, cacheWrite: 3.75) // sonnet default
    }

    /// GPT-5 class (Codex) approximate pricing.
    static let codexRate = Rate(input: 1.25, output: 10, cacheRead: 0.125, cacheWrite: 0)

    /// USD cost for a token split.
    static func cost(_ rate: Rate, input: Int, output: Int, cacheRead: Int, cacheWrite: Int) -> Double {
        (Double(input) * rate.input
            + Double(output) * rate.output
            + Double(cacheRead) * rate.cacheRead
            + Double(cacheWrite) * rate.cacheWrite) / 1_000_000
    }
}
