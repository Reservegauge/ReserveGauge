import SwiftUI

/// The expanded dashboard body, also rendered in the Settings preview.
struct DashboardContent: View {
    @EnvironmentObject var state: AppState

    private var hasData: Bool {
        let providers = Set(state.dashboardForecastProviders)
        return state.workingSnapshots.contains { providers.contains($0.provider) }
            || state.quotaUnavailableReasons.keys.contains { providers.contains($0) }
    }

    var body: some View {
        let settings = state.settings
        let selected = settings.dashboardProviders
        let cards = selected.filter { item in
            if item == .antigravity { return true }
            guard let provider = item.forecastProvider else { return true }
            return state.primaryForecast(provider) != nil || state.longForecast(provider) != nil
                || state.quotaUnavailableReasons[provider] != nil
        }
        let hidden = settings.hiddenDashboardSections
        let showsDetail = !hidden.contains(.forecast) && (hasData || selected.contains(.antigravity))
        let showsSections = showsDetail || (hasData && DashboardSection.allCases.contains { !hidden.contains($0) })
        let showsAgents = settings.showsDashboardAgents

        VStack(alignment: .leading, spacing: 12) {
            AgentsCard(monitor: state.activityMonitor)
            if !cards.isEmpty { providerCards(cards) }
            if showsSections { sections(showDetail: showsDetail) }
            if cards.isEmpty && !showsSections {
                if !hasData && (!selected.isEmpty || settings.trackedDisplayProviders.isEmpty) {
                    EmptyStateView(onEnableDemo: { state.setDemoMode(true) })
                } else if !showsAgents {
                    Card {
                        Text(selected.isEmpty ? "Choose what to show in Settings → Display."
                             : "Waiting for quota from the selected providers.")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func providerCards(_ cards: [DisplayProvider]) -> some View {
        VStack(spacing: 10) {
            ForEach(cards) { item in
                if item == .antigravity {
                    AntigravityUsageCard(
                        usage: state.antigravityDashboardUsage,
                        showRemaining: state.settings.showRemaining,
                        freshness: state.antigravityFreshnessLabel(),
                        forecasts: state.antigravityGroupForecasts,
                        hiddenPartnerNotice: state.hiddenAntigravityPartnerNotice)
                } else if let provider = item.forecastProvider {
                    ProviderSummaryCard(provider: provider)
                }
            }
        }
    }

    @ViewBuilder
    private func sections(showDetail: Bool) -> some View {
        let hidden = state.settings.hiddenDashboardSections
        if hasData, !hidden.contains(.otherAccounts) { OtherAccountsCard() }
        if showDetail { ForecastCard() }
        if hasData, !hidden.contains(.scenarios) { ScenarioCard() }
        if hasData, !hidden.contains(.recommendations) { RecommendationView() }
        if hasData, state.settings.dashboardProviders.contains(.claude), !hidden.contains(.extraUsage) { ExtraUsageView() }
        if hasData, !hidden.contains(.trends) { TrendsView() }
        if hasData, !hidden.contains(.dailyUsage) { DailyUsageView() }
    }
}
