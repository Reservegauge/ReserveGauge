import SwiftUI

/// Real daily token usage from local logs: last 7 days as bars + daily average.
struct DailyUsageView: View {
    @EnvironmentObject var state: AppState

    private var providers: [Provider] {
        state.sortedEnabledProviders.filter { state.hasUsageHistory($0) }
    }

    var body: some View {
        if !providers.isEmpty {
            Card {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Daily usage")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.textPrimary)
                        Spacer()
                        if state.settings.showSpendTracking {
                            Text("Today \(state.spendTodayTotal) · 30d \(state.spendLast30DaysTotal)")
                                .font(.monoNumber(11, weight: .semibold))
                                .foregroundStyle(Theme.textPrimary)
                        }
                    }
                    ForEach(providers, id: \.self) { providerRow($0) }
                    if let peak = state.peakUsageWindowLabel {
                        HStack(spacing: 5) {
                            Image(systemName: "clock.badge")
                                .font(.system(size: 10))
                                .foregroundStyle(Theme.accent)
                            Text("Most active \(peak)")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(Theme.textSecondary)
                            Spacer()
                        }
                    }
                    Text(state.settings.showSpendTracking
                         ? "This Mac's local logs only. Spend is estimated metered cost; on a flat plan it's the equivalent value you're getting."
                         : "This Mac's local logs only.")
                        .font(.system(size: 9))
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func providerRow(_ provider: Provider) -> some View {
        let series = state.dailyUsage(provider, days: 7)
        let maxTokens = max(1, series.map(\.tokens).max() ?? 1)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(provider.displayName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
                Text(state.settings.showSpendTracking
                     ? "avg \(NumberFormatting.tokens(Int(state.avgDailyTokens(provider))))/day · approx \(state.spendThisWeek(provider))/wk"
                     : "avg \(NumberFormatting.tokens(Int(state.avgDailyTokens(provider))))/day")
                    .font(.monoNumber(10))
                    .foregroundStyle(Theme.textSecondary)
            }
            // Column budget: value 13 + 3 + bar 36 + 3 + day 13 = 68 in a 70 frame.
            // Monospaced digits keep the value row visually aligned across days.
            HStack(alignment: .bottom, spacing: 5) {
                ForEach(series.indices, id: \.self) { i in
                    let t = series[i].tokens
                    let h = 36.0 * (Double(t) / Double(maxTokens))
                    VStack(spacing: 3) {
                        Text(t > 0 ? NumberFormatting.tokens(t) : "")
                            .font(.monoNumber(10))
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(i == series.count - 1 ? Theme.accent : Theme.accent.opacity(0.55))
                            .frame(height: max(t > 0 ? 3 : 1, h))
                        Text(String(series[i].day.suffix(2)))
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .help(t > 0 ? "\(series[i].day): \(NumberFormatting.tokens(t)) tokens"
                                : "\(series[i].day): no usage")
                }
            }
            .frame(height: 70, alignment: .bottom)
        }
    }
}
