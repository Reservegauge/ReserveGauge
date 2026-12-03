import SwiftUI

/// The expanded dashboard body, also rendered in the Settings preview.
struct DashboardContent: View {
    @EnvironmentObject var state: AppState

    private var hasData: Bool { !state.workingSnapshots.isEmpty || !state.quotaUnavailableReasons.isEmpty }

    var body: some View {
        let settings = state.settings
        let selected = settings.dashboardProviders
        let cards = selected.filter { item in
            guard let provider = item.forecastProvider else { return true }
            return state.primaryForecast(provider) != nil || state.longForecast(provider) != nil
                || state.quotaUnavailableReasons[provider] != nil
        }
        let showsSections = hasData && DashboardSection.allCases.contains { !settings.hiddenDashboardSections.contains($0) }
        let showsAgents = settings.activityOrbEnabled && settings.showAgentsInApp

        VStack(alignment: .leading, spacing: 12) {
            AgentsCard(monitor: state.activityMonitor)
            if !cards.isEmpty { providerCards(cards) }
            if showsSections { sections }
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
                if let provider = item.forecastProvider {
                    ProviderSummaryCard(provider: provider)
                } else if item == .antigravity {
                    AntigravityUsageCard(
                        usage: state.antigravityUsage.forDashboard(
                            showPartnerModels: state.settings.showAntigravityPartnerModels),
                        showRemaining: state.settings.showRemaining)
                }
            }
        }
    }

    @ViewBuilder
    private var sections: some View {
        let hidden = state.settings.hiddenDashboardSections
        if !hidden.contains(.otherAccounts) { OtherAccountsCard() }
        if !hidden.contains(.forecast) { ForecastCard() }
        if !hidden.contains(.scenarios) { ScenarioCard() }
        if !hidden.contains(.recommendations) { RecommendationView() }
        if !hidden.contains(.extraUsage) { ExtraUsageView() }
        if !hidden.contains(.trends) { TrendsView() }
        if !hidden.contains(.dailyUsage) { DailyUsageView() }
    }
}
