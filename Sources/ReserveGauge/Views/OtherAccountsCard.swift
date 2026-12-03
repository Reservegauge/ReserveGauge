import SwiftUI

/// Shows remembered accounts without treating their stored readings as live.
struct OtherAccountsCard: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        let visible = Set(state.dashboardForecastProviders)
        let accounts = state.otherAccounts.filter { visible.contains($0.provider) }
        if !accounts.isEmpty {
            Card {
                VStack(alignment: .leading, spacing: 9) {
                    Text("Remembered accounts")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                    ForEach(accounts) { account in
                        accountRow(account)
                    }
                    Text("Last known readings only. Sign in to confirm current availability.")
                        .font(.system(size: 9))
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder
    private func accountRow(_ account: RememberedAccount) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(account.provider.displayName)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Theme.textPrimary)
                Text(account.label)
                    .font(.system(size: 9.5))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                Spacer()
            }
            ForEach(account.windows.sorted { rank($0.windowKind) < rank($1.windowKind) }, id: \.windowKind) { window in
                rememberedWindow(window)
            }
        }
    }

    private func rememberedWindow(_ window: RememberedWindow) -> some View {
        let depleted = window.usedPercent >= 99.5
        let colour = depleted ? Theme.limited : Theme.accent
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(window.windowKind.displayName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 48, alignment: .leading)
                Spacer()
                Text(NumberFormatting.percent(window.usedPercent))
                    .font(.monoNumber(13, weight: .semibold))
                    .foregroundStyle(colour)
                Text("used")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(Theme.textTertiary)
            }
            DepletionBar(usedPercent: window.usedPercent, colour: colour, height: 9)
            resetDetail(window, depleted: depleted, colour: colour)
        }
        .accessibilityElement(children: .combine)
    }

    private func rank(_ kind: WindowKind) -> Int {
        switch kind {
        case .fiveHour: return 0
        case .sevenDay: return 1
        case .weekly:   return 2
        default:        return 3
        }
    }

    @ViewBuilder
    private func resetDetail(_ window: RememberedWindow, depleted: Bool, colour: Color) -> some View {
        switch window.resetState() {
        case .expected(let reset):
            HStack(spacing: 5) {
                Image(systemName: depleted ? "exclamationmark.triangle.fill" : "clock")
                    .font(.system(size: 10))
                    .foregroundStyle(colour)
                Text(depleted ? "Depleted at last reading" : "Last known usage")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(depleted ? colour : Theme.textSecondary)
                Spacer()
                Label("\(TimeFormatting.clockWithDay(reset)) (\(TimeFormatting.countdown(reset.timeIntervalSinceNow)))", systemImage: "clock")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.textSecondary)
                    .labelStyle(.titleAndIcon)
            }
        case .elapsed:
            VStack(alignment: .leading, spacing: 1) {
                Text("Expected reset time passed")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Theme.watch)
                Text("Sign in to confirm current availability.")
                    .font(.system(size: 9.5))
                    .foregroundStyle(Theme.textSecondary)
            }
        case .unknown:
            VStack(alignment: .leading, spacing: 1) {
                Text("Expected reset time unknown")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
                Text("Sign in to refresh usage.")
                    .font(.system(size: 9.5))
                    .foregroundStyle(Theme.textSecondary)
            }
        }
    }
}

private struct DepletionBar: View {
    var usedPercent: Double
    var colour: Color
    var height: CGFloat = 5

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.08))
                Capsule().fill(colour).frame(width: proxy.size.width * CGFloat(min(max(usedPercent, 0), 100) / 100))
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}
