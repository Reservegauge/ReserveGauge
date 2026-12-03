import SwiftUI

struct RecommendationView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        let providers = Set(state.dashboardForecastProviders)
        let visible = state.recommendations.filter { $0.provider.map(providers.contains) ?? true }
        let groups = RecommendationEngine.dashboardGroups(for: visible)
        if !groups.isEmpty {
            Card {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(groups.prefix(3)) { group in
                        let rec = group.recommendation
                        if let action = rec.dashboardAction, !group.providers.isEmpty {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(ListFormatter.localizedString(byJoining: group.providers.map(\.displayName)))
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(Theme.textPrimary)
                                Text(action)
                                    .font(.system(size: 11))
                                    .foregroundStyle(Theme.textSecondary)
                            }
                            .accessibilityElement(children: .combine)
                        } else {
                            Text(rec.message)
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.textSecondary)
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
