import SwiftUI

/// Activity and quota tracking for the providers visible on the dashboard.
struct AgentsCard: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var monitor: ActivityMonitor

    var body: some View {
        let settings = state.settings
        let providers = settings.dashboardProviders
        if settings.showsDashboardAgents {
            Card {
                VStack(alignment: .leading, spacing: 9) {
                    Text("Agents")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                    VStack(spacing: 5) {
                        ForEach(providers) { provider in
                            switch provider {
                            case .codex:
                                activityRow(provider, state: settings.demoMode ? .working : monitor.codexState,
                                            count: settings.demoMode ? 3 : monitor.codexActive, nameOffset: 74)
                            case .claude:
                                activityRow(provider, state: settings.demoMode ? .done : monitor.claudeState,
                                            count: settings.demoMode ? 0 : monitor.claudeActive, nameOffset: 110)
                            case .antigravity:
                                activityRow(provider, state: monitor.antigravityActive > 0 ? .working : .idle,
                                            count: monitor.antigravityActive, nameOffset: 110)
                            case .grok, .copilot:
                                row(provider, status: "Quota only", color: Theme.textSecondary) {
                                    ProviderCardMark(provider: provider)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func activityRow(_ provider: DisplayProvider, state: ToolActivity, count: Int, nameOffset: CGFloat) -> some View {
        let subagents = state == .working ? monitor.activeSubagents[provider.forecastProvider ?? .antigravity, default: 0] : 0
        let status = statusText(state, count: count)
        let detail = subagents == 1 ? "1 subagent" : "\(subagents) subagents"
        return row(provider, status: subagents > 0 ? "\(status) · \(detail)" : status, color: statusColor(state)) {
            ProviderActivityMark(provider: provider, working: state == .working)
        }
        .contentShape(Rectangle())
        .quickHelp(subagents > 0 ? "\(tooltip(provider.name, state, count: count)), including \(detail)"
                   : tooltip(provider.name, state, count: count), xOffset: nameOffset)
    }

    private func row<Mark: View>(_ provider: DisplayProvider, status: String, color: Color,
                                 @ViewBuilder mark: () -> Mark) -> some View {
        HStack(spacing: 8) {
            mark()
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
            HStack(alignment: .firstTextBaseline) {
                Text(provider.name)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                Text(status)
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(color)
            }
        }
        .frame(minHeight: 20)
        .accessibilityElement(children: .combine)
    }

    /// Fuller status shown as the native macOS hover tooltip.
    private func tooltip(_ name: String, _ state: ToolActivity, count: Int) -> String {
        switch state {
        case .working: return count > 1 ? "\(name): \(count) agents running now" : "\(name): 1 agent running now"
        case .done:    return "\(name): last run finished"
        case .idle:    return "\(name): idle, nothing running"
        }
    }

    private func statusText(_ state: ToolActivity, count: Int) -> String {
        switch state {
        case .working: return count > 1 ? "\(count) running" : "Running"
        case .done:    return "Finished"
        case .idle:    return "Idle"
        }
    }

    private func statusColor(_ state: ToolActivity) -> Color {
        switch state {
        case .working: return Theme.textPrimary
        case .done:    return Theme.safe
        case .idle:    return Theme.textTertiary
        }
    }
}
