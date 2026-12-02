import SwiftUI

/// Claude pre-paid overage ("extra usage") — REAL money spent once you exceed
/// the plan. Shows the amount used and, if a budget is set, progress toward it
/// with a colour warning. Only appears when the account has overage enabled.
struct ExtraUsageView: View {
    @EnvironmentObject var state: AppState

    private var usage: ClaudeOAuthUsage.ExtraUsage? { state.claudeExtraUsage }

    var body: some View {
        if let u = usage, u.enabled, u.usedAmount > 0 || (u.currency == "GBP" && state.settings.extraUsageBudgetGBP > 0) {
            Card {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Claude Code overage")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Text("\(u.formatted(u.usedAmount)) used")
                            .font(.monoNumber(12, weight: .semibold))
                            .foregroundStyle(colour(u))
                    }
                    if let cap = budgetCap(u), cap > 0 {
                        UsageBar(used: min(100, u.usedAmount / cap * 100), color: colour(u))
                        Text("\(u.formatted(u.usedAmount)) of \(u.formatted(cap)) budget · \(Int((u.usedAmount / cap * 100).rounded()))%")
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.textTertiary)
                    } else {
                        Text(u.currency == "GBP"
                             ? "Extra usage beyond your plan. Set a budget in Settings to get warned."
                             : "Extra usage billed in \(u.currency).")
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    /// User budget takes precedence; fall back to any account-side limit.
    private func budgetCap(_ u: ClaudeOAuthUsage.ExtraUsage) -> Double? {
        u.currency == "GBP" && state.settings.extraUsageBudgetGBP > 0 ? state.settings.extraUsageBudgetGBP : u.limitAmount
    }

    private func colour(_ u: ClaudeOAuthUsage.ExtraUsage) -> Color {
        guard let cap = budgetCap(u), cap > 0 else { return Theme.textPrimary }
        let frac = u.usedAmount / cap
        if frac >= 1 { return Theme.limited }
        if frac >= 0.8 { return Theme.watch }
        return Theme.safe
    }
}
