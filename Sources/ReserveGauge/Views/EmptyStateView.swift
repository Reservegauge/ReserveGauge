import SwiftUI

struct EmptyStateView: View {
    @EnvironmentObject var state: AppState
    var onEnableDemo: () -> Void
    @State private var claudeMessage: String?

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "gauge.with.dots.needle.0percent")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(Theme.textTertiary)
            Text(state.codexAvailable ? "Connecting to Codex…" : "Nothing connected yet")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            Text(state.codexAvailable
                 ? "Codex usage should appear in a few seconds. Connect Claude to add its quota too."
                 : "Install the Codex CLI for live usage, or connect Claude below.")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            Text("Tracks Claude Code (terminal/IDE) and Codex, not the claude.ai chat app.")
                .font(.system(size: 9.5))
                .foregroundStyle(Theme.textTertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            if let claudeMessage {
                Text(claudeMessage).font(.system(size: 10)).foregroundStyle(Theme.textTertiary)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                pill("Connect Claude") { claudeMessage = SourceDistribution.allowsBundledIntegrations
                        ? state.installClaudeBridge() : "Sign in to Claude Code, then refresh ReserveGauge." }
                pill("Demo mode", filled: false) { onEnableDemo() }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }

    private func pill(_ title: String, filled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 11.5, weight: .semibold))
                .padding(.horizontal, 14).padding(.vertical, 6)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background((filled ? Theme.accent.opacity(0.22) : Color.white.opacity(0.06)), in: Capsule())
        .overlay(Capsule().stroke(filled ? Theme.accent.opacity(0.5) : Theme.stroke, lineWidth: 1))
        .foregroundStyle(Theme.textPrimary)
        .hoverHighlight(cornerRadius: 14)
    }
}
