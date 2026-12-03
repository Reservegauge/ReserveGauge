import SwiftUI

/// Provider setup and reading status for onboarding and Settings.
struct ProviderConnectList: View {
    @EnvironmentObject var state: AppState
    /// Which providers to show. Defaults to all.
    var providers: [Provider] = Provider.supported

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(providers, id: \.self) { provider in
                let status = ProviderConnectionPresentation.resolve(
                    provider: provider, connection: state.providerConnections[provider],
                    health: state.providerHealth[provider], snapshots: state.workingSnapshots,
                    demoMode: state.settings.demoMode,
                    unavailableQuotaReason: state.quotaUnavailableReasons[provider])
                connectionRow(name: provider.displayName) {
                    Text(status.text)
                        .font(.system(size: 10))
                        .foregroundStyle(status.isSuccess ? Theme.safe : Theme.textSecondary)
                }
            }
            if state.settings.trackedDisplayProviders.contains(.antigravity) {
                connectionRow(name: DisplayProvider.antigravity.name) {
                    if case .unavailable(let message) = state.antigravityUsage {
                        Text(message)
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.textSecondary)
                    } else {
                        ProviderReadingLabel(freshness: state.antigravityFreshnessLabel(), source: "CLI")
                    }
                }
            }
        }
    }

    private func connectionRow<Status: View>(name: String, @ViewBuilder status: () -> Status) -> some View {
        HStack(alignment: .top, spacing: 7) {
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
                status().fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
    }
}
