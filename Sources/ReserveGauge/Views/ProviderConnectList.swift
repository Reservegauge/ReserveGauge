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
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: status.isSuccess ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 11))
                        .foregroundStyle(status.isSuccess ? Theme.safe : Theme.textTertiary)
                        .frame(width: 14)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(provider.displayName)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Theme.textSecondary)
                        Text(status.text)
                            .font(.system(size: 10))
                            .foregroundStyle(status.isSuccess ? Theme.textTertiary : Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }
}
