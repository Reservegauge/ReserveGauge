import SwiftUI

/// The full popover content shown from the menu bar.
struct PopoverView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject private var updateDriver = PopoverUpdateDriver.shared
    @State private var showSettings = CommandLine.arguments.contains("--start-settings")

    private var hasData: Bool { !state.workingSnapshots.isEmpty || !state.quotaUnavailableReasons.isEmpty }

    var body: some View {
        Group {
            if !state.settings.hasOnboarded {
                OnboardingView(onDismiss: { withAnimation { state.completeOnboarding() } })
                    .transition(.opacity)
            } else if showSettings {
                SettingsView(onBack: { showSettings = false })
                    .transition(.opacity)
            } else {
                main
                    .transition(.opacity)
            }
        }
        // Settings swap is instant (no animated resize): animating the popover's
        // size change crashed Auto Layout. Onboarding->main can still animate.
        .animation(.easeInOut(duration: 0.2), value: state.settings.hasOnboarded)
        .frame(width: Theme.popoverWidth, height: Theme.popoverHeight)
        .background(GlassBackground())
    }

    private var main: some View {
        VStack(alignment: .leading, spacing: 0) {
            HeaderView(
                onSettings: { showSettings = true },
                onRefresh: {
                    state.refreshAntigravityUsage(force: true)
                    state.refresh()
                    state.refreshCodexResetCredits()
                }
            )
            .padding(14)

            Divider().overlay(Theme.divider)

            GlassScroll {
                VStack(alignment: .leading, spacing: 12) {
                    AgentsCard(monitor: state.activityMonitor)   // live agents — above usage
                    if hasData { providerCards }
                    if state.settings.showAntigravityUsage && !state.settings.demoMode {
                        AntigravityUsageCard(usage: state.antigravityUsage, showRemaining: state.settings.showRemaining)
                    }
                    if hasData {
                        OtherAccountsCard()          // remembered signed-out accounts — free
                        ForecastCard()
                        ScenarioCard()
                        RecommendationView()
                        ExtraUsageView()          // real spend — free
                        TrendsView()
                        DailyUsageView()          // raw history — free
                    } else if !state.settings.showAntigravityUsage || state.settings.demoMode {
                        EmptyStateView(onEnableDemo: { state.setDemoMode(true) })
                    }
                }
                .padding(14)
            }
            .frame(maxHeight: .infinity)

            footer
        }
        .frame(width: Theme.popoverWidth, height: Theme.popoverHeight)
    }

    private var providerCards: some View {
        VStack(spacing: 10) {
            ForEach(state.sortedEnabledProviders, id: \.self) { provider in
                if state.primaryForecast(provider) != nil || state.longForecast(provider) != nil || state.quotaUnavailableReasons[provider] != nil {
                    ProviderSummaryCard(provider: provider)
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            if state.settings.demoMode && !CommandLine.arguments.contains("--capture") {
                Label("Demo data", systemImage: "wand.and.stars")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textTertiary)
            } else if let last = state.lastRefresh {
                Text("Updated \(TimeFormatting.clock(last))")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textTertiary)
            }
            Spacer()
            Text("Forecasts free")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Theme.accent)
            if Updater.shared.isConfigured {
                updateControl
            }
            Button("Quit") { NSApplication.shared.terminate(nil) }
                .buttonStyle(.plain)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .overlay(Rectangle().fill(Theme.divider).frame(height: 1), alignment: .top)
    }

    /// Inline update status/action, replacing Sparkle's own windows so it never
    /// steals focus or pulls the app out of the menu bar.
    @ViewBuilder
    private var updateControl: some View {
        switch updateDriver.state {
        case .idle:
            Button("Check for updates") { Updater.shared.checkForUpdates() }
                .buttonStyle(.plain)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
        case .checking:
            Text("Checking…")
                .font(.system(size: 10))
                .foregroundStyle(Theme.textTertiary)
        case .upToDate:
            Text("Up to date")
                .font(.system(size: 10))
                .foregroundStyle(Theme.textTertiary)
        case .error(let message):
            Text(message)
                .font(.system(size: 10))
                .foregroundStyle(Theme.textTertiary)
                .lineLimit(1)
        case .updateAvailable(let version):
            Button("Update to \(version)") { updateDriver.install() }
                .buttonStyle(.plain)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.accent)
        case .downloading(let progress):
            Text(progress.map { "Downloading \(Int($0 * 100))%" } ?? "Downloading…")
                .font(.system(size: 10))
                .foregroundStyle(Theme.textTertiary)
        case .extracting:
            Text("Extracting…")
                .font(.system(size: 10))
                .foregroundStyle(Theme.textTertiary)
        case .readyToInstall:
            Button("Restart to update") { updateDriver.install() }
                .buttonStyle(.plain)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.accent)
        case .installing:
            Text("Installing…")
                .font(.system(size: 10))
                .foregroundStyle(Theme.textTertiary)
        }
    }
}
