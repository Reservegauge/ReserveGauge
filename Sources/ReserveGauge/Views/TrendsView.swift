import SwiftUI

/// Week-over-week usage trend per provider: this week's tokens, the change vs
/// last week, and a small 4-week sparkline. Answers "am I ramping up?".
struct TrendsView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        let providers = Set(state.dashboardHistoryProviders)
        if !providers.isEmpty {
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Trend · this week vs last")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                    ForEach(state.settings.dashboardProviders) { item in
                        if let provider = item.forecastProvider, providers.contains(provider) {
                            row(provider)
                        } else {
                            NoDashboardHistoryRow(provider: item)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func row(_ provider: Provider) -> some View {
        let t = state.weekTrend(provider)
        HStack(spacing: 10) {
            Text(provider.displayName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.textPrimary)
                .frame(width: 86, alignment: .leading)

            sparkline(t.weeks)
                .frame(width: 64, height: 20)

            Text(NumberFormatting.tokens(t.thisWeek))
                .font(.monoNumber(11.5, weight: .medium))
                .foregroundStyle(Theme.textSecondary)

            Spacer(minLength: 4)

            if let d = t.deltaPct {
                let up = d >= 0
                // Heavier usage trending up is a watch signal; easing off is good.
                let colour = abs(d) < 5 ? Theme.textTertiary : (up ? Theme.watch : Theme.safe)
                Label("\(up ? "+" : "")\(Int(d.rounded()))%", systemImage: up ? "arrow.up.right" : "arrow.down.right")
                    .labelStyle(.titleAndIcon)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(colour)
            } else {
                Text("new")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textTertiary)
            }
        }
    }

    /// Minimal bar sparkline of weekly totals (oldest → newest), newest accented.
    private func sparkline(_ weeks: [Int]) -> some View {
        let maxV = max(1, weeks.max() ?? 1)
        return HStack(alignment: .bottom, spacing: 3) {
            ForEach(Array(weeks.enumerated()), id: \.offset) { i, v in
                let newest = i == weeks.count - 1
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(newest ? Theme.accent : Color.white.opacity(0.22))
                    .frame(maxWidth: .infinity)
                    .frame(height: max(2, 20 * CGFloat(v) / CGFloat(maxV)))
            }
        }
    }
}
