import SwiftUI

/// Main forecast section: focus picker, summary lines, and the range chart.
struct ForecastCard: View {
    @EnvironmentObject var state: AppState

    @Namespace private var providerSelection

    var body: some View {
        let providers = state.settings.dashboardProviders
        let focus = state.dashboardForecastFocus
        let antigravity = state.showsAntigravityDetails
        if focus != nil || antigravity {
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    if providers.count > 1 {
                        let selection = antigravity ? .antigravity
                            : focus.flatMap { DisplayProvider(rawValue: $0.provider.rawValue) }
                        providerTabs(providers, selection: selection)
                    }
                    if antigravity {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .firstTextBaseline) {
                                Text("Forecast unavailable")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(Theme.textPrimary)
                                Spacer()
                                ProviderReadingLabel(freshness: state.antigravityFreshnessLabel(), source: "CLI")
                            }
                            Text("See current quota and reset times above.")
                                .font(.system(size: 10.5))
                                .foregroundStyle(Theme.textSecondary)
                        }
                    } else if let focus {
                        ForecastCardContent(provider: focus.provider, window: focus.window)
                    }
                }
            }
        }
    }

    /// Segmented switch using the same dashboard visibility as the chart and focus menu.
    private func providerTabs(_ providers: [DisplayProvider], selection: DisplayProvider?) -> some View {
        HStack(spacing: 2) {
            ForEach(providers) { p in
                let selected = selection == p
                Button {
                    withAnimation(.spring(response: 0.22, dampingFraction: 0.8)) {
                        if p == .antigravity {
                            state.selectAntigravityTab()
                        } else if let provider = p.forecastProvider {
                            state.setFocusedProvider(provider)
                        }
                    }
                } label: {
                    Text(p == .antigravity ? "Antigravity" : p.name)
                        .font(.system(size: 11, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .foregroundStyle(selected ? Theme.textPrimary : Theme.textSecondary)
                        .background {
                            if selected {
                                GlassSelectionPill()
                                    .matchedGeometryEffect(id: "provtab", in: providerSelection)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .glassSurface(cornerRadius: 11)
    }
}

private struct ForecastCardContent: View {
    @EnvironmentObject var state: AppState

    let provider: Provider
    let window: WindowKind
    private var forecast: ForecastResult? { state.forecast(provider, window) }
    private var series: [UsageSnapshot] { state.series(provider, window) }
    private var pace: PaceResult? {
        state.longForecast(provider)?.id == forecast?.id || window == .monthly ? state.paces[provider] : nil
    }
    private var isLongWindow: Bool { window == .sevenDay || window == .weekly || window == .monthly }

    var body: some View {
        Group {
            headerRow
            summaryLines
            if let forecast, !forecast.isInactiveWindow {
                RangeChartView(series: series, forecast: forecast, pace: pace, showIdealPace: isLongWindow, showRemaining: state.settings.showRemaining)
                    .equatable()
            }
            if forecast != nil {
                ForecastControlView()
            }
            if provider == .claude, ClaudeOAuthUsage.isPooledAccount {
                Text(ClaudeOAuthUsage.forecastsReliable
                     ? "Team plan: forecasting your personal Code allocation\(ClaudeOAuthUsage.personalTierLabel.map { " (\($0))" } ?? ""). A shared org pool, if any, isn't visible to the app."
                     : "Team plan: estimates unavailable — Anthropic doesn't expose your individual usage on this seat.")
                    .font(.system(size: 9.5))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var headerRow: some View {
        HStack {
            Text(forecast == nil ? provider.displayName : "\(provider.displayName) \(window.longName)")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            Spacer()
            if !state.availableSeries.isEmpty { focusPicker }
        }
    }

    private var focusPicker: some View {
        Menu {
            Button {
                state.settings.focusAuto = true   // back to auto-tracking the risk
                state.refresh()
            } label: {
                Label("Auto · most at risk", systemImage: state.settings.focusAuto ? "checkmark" : "wand.and.stars")
            }
            Divider()
            ForEach(state.availableSeries.indices, id: \.self) { i in
                let pair = state.availableSeries[i]
                Button {
                    state.settings.focusAuto = false   // manual pick pins the focus
                    state.settings.focusedProvider = pair.0
                    state.settings.focusedWindow = pair.1
                } label: {
                    Text("\(pair.0.displayName) · \(pair.1.displayName)")
                }
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: state.settings.focusAuto ? "wand.and.stars" : "rectangle.2.swap")
                Text(state.settings.focusAuto ? "Auto" : "Focus")
            }
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(state.settings.focusAuto ? Theme.accent : Theme.textSecondary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    @ViewBuilder
    private var summaryLines: some View {
        if let forecast {
            VStack(alignment: .leading, spacing: 5) {
                if forecast.isInactiveWindow {
                    fact("No active window")
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        headline(forecast)
                        Spacer(minLength: 6)
                        forecast.status.pill
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) { summaryFacts(forecast) }
                        VStack(alignment: .leading, spacing: 2) { summaryFacts(forecast) }
                    }
                    forecastContext(forecast)
                }
            }
        } else {
            fact(state.quotaUnavailableReasons[provider] ?? "Waiting for quota readings.")
        }
    }

    @ViewBuilder
    private func headline(_ forecast: ForecastResult) -> some View {
        if let out = forecast.runOutAt {
            let early = forecast.resetAt.flatMap { $0 > out ? TimeFormatting.countdown($0.timeIntervalSince(out)) : nil }
            VStack(alignment: .leading, spacing: 2) {
                headlineValue(TimeFormatting.clockWithDay(out), color: Theme.risky)
                fact(early.map { "Estimated run-out · \($0) before reset" } ?? "Estimated run-out")
            }
        } else if let projected = forecast.projectedUsedAtReset,
                  forecast.projectedCurve != nil || forecast.burnRatePercentPerHour != nil {
            if projected > 100 {
                headlineValue("Limit likely before reset", color: Theme.risky)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    headlineValue("\(state.meter(projected)) \(state.meterNoun) at reset",
                                  color: forecast.status == .safe ? Theme.textPrimary : Theme.color(for: forecast.status))
                    fact("Estimated")
                }
            }
        } else {
            headlineValue("\(state.meter(forecast.currentUsedPercent)) \(state.meterNoun) now", color: Theme.textPrimary)
        }
    }

    private func headlineValue(_ value: String, color: Color) -> some View {
        Text(value)
            .font(.monoNumber(19, weight: .semibold))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func summaryFacts(_ forecast: ForecastResult) -> some View {
        if forecast.runOutAt != nil || (forecast.projectedUsedAtReset != nil
                                        && (forecast.projectedCurve != nil || forecast.burnRatePercentPerHour != nil)) {
            fact("\(state.meter(forecast.currentUsedPercent)) \(state.meterNoun) now")
        }
        if let reset = forecast.resetAt {
            fact("Resets \(TimeFormatting.clockWithDay(reset))")
                .help(TimeFormatting.relativeCountdown(forecast.timeUntilReset))
        }
    }

    private func fact(_ text: String) -> some View {
        Text(text)
            .font(.monoNumber(10.5, weight: .medium))
            .foregroundStyle(Theme.textSecondary)
    }

    private func forecastContext(_ forecast: ForecastResult) -> some View {
        let confidence = "Input confidence: " + forecast.confidence.label
        let evidence = forecast.usesRecentDailyPace ? "Based on recent daily pace" : forecast.baselineEvidenceLabel
        let detail = [evidence, "Confidence in the available data. This does not measure forecast accuracy."]
            .compactMap { $0 }
            .joined(separator: "\n")
        return HStack(spacing: 8) {
            Text(confidence)
                .foregroundStyle(Theme.textSecondary)
                .help(detail)
                .accessibilityHint(detail)
            Spacer(minLength: 8)
            if let pace, isLongWindow, let comparison = evenPaceLabel(pace.verdict) {
                Text(comparison)
                    .foregroundStyle(Theme.textSecondary)
                    .help("Compares current usage with an even spread through the quota window.")
            }
        }
        .font(.system(size: 9.5))
        .padding(.top, 1)
    }

    private func evenPaceLabel(_ verdict: PaceResult.Verdict) -> String? {
        switch verdict {
        case .underPace: return "Below even pace"
        case .onPace: return "At even pace"
        case .overPace: return "Above even pace"
        case .noData: return nil
        }
    }
}
