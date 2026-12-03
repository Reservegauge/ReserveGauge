import SwiftUI

/// Main forecast section: focus picker, summary lines, and the range chart.
struct ForecastCard: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        if let focus = state.dashboardForecastFocus {
            ForecastCardContent(provider: focus.provider, window: focus.window)
        }
    }
}

private struct ForecastCardContent: View {
    @EnvironmentObject var state: AppState
    @Namespace private var provNS

    let provider: Provider
    let window: WindowKind
    private var forecast: ForecastResult? { state.forecast(provider, window) }
    private var series: [UsageSnapshot] { state.series(provider, window) }
    private var pace: PaceResult? {
        state.longForecast(provider)?.id == forecast?.id || window == .monthly ? state.paces[provider] : nil
    }
    private var isLongWindow: Bool { window == .sevenDay || window == .weekly || window == .monthly }

    private var tabProviders: [Provider] { state.dashboardForecastProviders }

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                if tabProviders.count > 1 { providerTabs }
                headerRow
                summaryLines
                if let forecast, !forecast.isInactiveWindow {
                    RangeChartView(series: series, forecast: forecast, pace: pace, showIdealPace: isLongWindow, showRemaining: state.settings.showRemaining)
                        .equatable()
                }
                if forecast != nil {
                    ForecastControlView()
                    Text(state.settings.forecastBasis.detail)
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(2)
                        .frame(height: 26, alignment: .top)
                        .frame(maxWidth: .infinity, alignment: .leading)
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
    }

    /// Segmented switch using the same dashboard visibility as the chart and focus menu.
    private var providerTabs: some View {
        HStack(spacing: 2) {
            ForEach(tabProviders, id: \.self) { p in
                let selected = provider == p
                Button {
                    withAnimation(.spring(response: 0.22, dampingFraction: 0.8)) {
                        state.setFocusedProvider(p)
                    }
                } label: {
                    Text(p.displayName)
                        .font(.system(size: 11, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .foregroundStyle(selected ? Theme.textPrimary : Theme.textSecondary)
                        .background {
                            if selected {
                                GlassSelectionPill()
                                    .matchedGeometryEffect(id: "provtab", in: provNS)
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

    /// "approx 22:36 (in 3h 15m) · 1h 26m early" — run-out clock, countdown, and
    /// how far before the reset it lands.
    private func runOutDetail(_ out: Date, reset: Date?) -> String {
        var s = "approx \(TimeFormatting.clockWithDay(out)) (in \(TimeFormatting.countdown(out.timeIntervalSinceNow)))"
        if let reset, reset > out {
            s += " · \(TimeFormatting.countdown(reset.timeIntervalSince(out))) early"
        }
        return s
    }

    @ViewBuilder
    private var summaryLines: some View {
        if let f = forecast {
            VStack(alignment: .leading, spacing: 3) {
                summaryRow("Current", f.isInactiveWindow ? "No active window" : "\(state.meter(f.currentUsedPercent)) \(state.meterNoun)", Theme.textPrimary)
                if let proj = f.projectedUsedAtReset, f.projectedCurve != nil || f.burnRatePercentPerHour != nil {
                    summaryRow(f.usesRecentDailyPace ? "Recent daily pace" : (f.baselineEvidenceStart != nil ? "Recent usage" : "At \(f.basis.shortLabel) pace"),
                               "approx \(state.meter(proj, allowNegative: true)) \(state.meterNoun) at reset",
                               proj > 100 ? Theme.risky : Theme.textSecondary)
                }
                if f.usesRecentDailyPace, let usual = f.usualProjectedUsedAtReset {
                    summaryRow(f.baselineLabel, "approx \(state.meter(usual, allowNegative: true)) \(state.meterNoun) at reset", Theme.textTertiary)
                }
                if let evidence = f.baselineEvidenceLabel {
                    HStack(alignment: .firstTextBaseline) {
                        summaryLabel("").accessibilityHidden(true)
                        Text(evidence)
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.textTertiary)
                        Spacer()
                    }
                }
                if f.projectedCurve != nil || f.burnRatePercentPerHour != nil {
                    let label = state.settings.showRemaining ? "Runs out" : "Time to limit"
                    if let out = f.runOutAt {
                        // Absolute clock + countdown, plus how far before reset it lands.
                        summaryRow(label, runOutDetail(out, reset: f.resetAt), Theme.risky)
                    } else {
                        summaryRow(label, "not before reset", Theme.textSecondary)
                    }
                }
                if let pace, isLongWindow {
                    summaryRow("Cycle pace", pace.verdict.rawValue, Theme.color(for: pace.verdict))
                }
                if let resets = TimeFormatting.resetPhrase(f.resetAt) {
                    let countdown = f.timeUntilReset.map { " (\(TimeFormatting.countdown($0)))" } ?? ""
                    summaryRow("Resets", resets.replacingOccurrences(of: "resets ", with: "") + countdown,
                               Theme.textSecondary)
                }
                HStack {
                    summaryLabel("Status")
                    if f.isInactiveWindow {
                        Text("Inactive").font(.system(size: 10)).foregroundStyle(Theme.textSecondary)
                    } else {
                        f.status.pill
                    }
                    Spacer()
                    Text("Input confidence: " + f.confidence.label)
                        .font(.system(size: 9.5))
                        .foregroundStyle(Theme.textTertiary)
                        .help("Confidence in the available input data. This does not measure forecast accuracy.")
                }
                .padding(.top, 1)
            }
        } else {
            Text(state.quotaUnavailableReasons[provider] ?? "Waiting for quota readings.")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private func summaryRow(_ label: String, _ value: String, _ color: Color) -> some View {
        HStack(alignment: .firstTextBaseline) {
            summaryLabel(label)
            Text(value)
                .font(.monoNumber(11.5, weight: .medium))
                .foregroundStyle(color)
            Spacer()
        }
    }

    private func summaryLabel(_ label: String) -> some View {
        Text(label)
            .font(.system(size: 11))
            .foregroundStyle(Theme.textTertiary)
            .frame(width: 96, alignment: .leading)
    }
}
