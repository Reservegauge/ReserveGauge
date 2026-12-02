import SwiftUI

/// First-run note. Codex connects automatically; Claude needs the one-tap bridge.
struct OnboardingView: View {
    @EnvironmentObject var state: AppState
    var onDismiss: () -> Void
    @State private var claudeMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Connect coding tools")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            ProviderConnectList()

            Text("The app contacts providers for current limits, checks for updates and records anonymous install and first-read events. Your usage history stays on your Mac. No passwords are needed.")
                .font(.system(size: 10))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)

            if let claudeMessage {
                Text(claudeMessage)
                    .font(.system(size: 10)).foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                state.setDemoMode(true)
                onDismiss()
            } label: {
                Label("Preview sample forecast", systemImage: "sparkles")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.accent)

            HStack(spacing: 8) {
                Button {
                    claudeMessage = SourceDistribution.allowsBundledIntegrations
                        ? state.installClaudeBridge() : "Sign in to Claude Code, then refresh ReserveGauge."
                    state.refreshConnections()
                } label: {
                    Text("Connect Claude")
                        .font(.system(size: 11.5, weight: .semibold))
                        .frame(maxWidth: .infinity).padding(.vertical, 7)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(Theme.accent.opacity(0.22), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(Theme.accent.opacity(0.5), lineWidth: 1))
                .foregroundStyle(Theme.textPrimary)
                .hoverHighlight(cornerRadius: 9)

                Button(action: onDismiss) {
                    Text("Done")
                        .font(.system(size: 11.5, weight: .semibold))
                        .frame(maxWidth: .infinity).padding(.vertical, 7)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(Theme.stroke, lineWidth: 1))
                .foregroundStyle(Theme.textPrimary)
                .hoverHighlight(cornerRadius: 9)
            }
        }
        .padding(16)
        .frame(width: Theme.popoverWidth, height: Theme.popoverHeight)
        .onAppear { state.refreshConnections() }
    }
}
