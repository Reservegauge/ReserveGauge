import SwiftUI

/// Main forecast section: focus picker, summary lines, and the range chart.
struct ForecastCard: View {
    @EnvironmentObject var state: AppState

    @Namespace private var providerSelection

    var body: some View {
        let providers = state.settings.dashboardProviders
        let focus = state.dashboardForecastFocus
        if let focus {
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    if providers.count > 1 {
                        let selection = DisplayProvider(rawValue: focus.provider.rawValue)
                        providerTabs(providers, selection: selection)
                    }
                    ForecastCardContent(provider: focus.provider, window: focus.window)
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
                        if let provider = p.forecastProvider {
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
    private var isAntigravityUnavailable: Bool {
        if provider == .antigravity, case .unavailable = state.antigravityDashboardUsage { return true }
        return false
    }
    private var activeGroupKey: String? {
        provider == .antigravity ? state.activeAntigravityGroupKey(for: window) : nil
    }
    private var visibleAntigravityGroups: [(key: String?, displayName: String)] {
        provider == .antigravity ? state.visibleAntigravityGroups : []
    }
    private var activeGroupDisplayName: String? {
        guard provider == .antigravity, visibleAntigravityGroups.count > 1 else { return nil }
        let key = activeGroupKey
        return visibleAntigravityGroups.first { $0.key == key }?.displayName
    }
    private var forecast: ForecastResult? {
        if provider == .antigravity {
            if isAntigravityUnavailable { return nil }
            return state.antigravityForecast(groupKey: activeGroupKey, window: window) ?? state.forecast(provider, window)
        }
        return state.forecast(provider, window)
    }
    private var series: [UsageSnapshot] {
        if provider == .antigravity {
            return state.antigravitySeries(groupKey: activeGroupKey, window: window)
        }
        return state.series(provider, window)
    }
    private var pace: PaceResult? {
        guard isLongWindow else { return nil }
        if provider == .antigravity {
            return state.antigravityPace(groupKey: activeGroupKey) ?? state.paces[provider]
        }
        return state.longForecast(provider)?.id == forecast?.id || window == .monthly ? state.paces[provider] : nil
    }
    private var isLongWindow: Bool { window == .sevenDay || window == .weekly || window == .monthly }

    var body: some View {
        Group {
            headerRow
            if provider == .antigravity && visibleAntigravityGroups.count > 1 {
                antigravityGroupPicker(visibleAntigravityGroups)
            }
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
        let available = state.availableSeries
        let singleProvider = state.settings.dashboardProviders.count <= 1
        let titlePrefix: String = {
            guard let groupName = activeGroupDisplayName else { return provider.displayName }
            return singleProvider ? "\(provider.displayName) · \(groupName)" : groupName
        }()
        return HStack {
            Text(forecast == nil ? titlePrefix : "\(titlePrefix) \(window.longName)")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            Spacer()
            if !available.isEmpty { focusPicker(available) }
        }
    }

    private func antigravityGroupPicker(_ groups: [(key: String?, displayName: String)]) -> some View {
        let selectedKey = activeGroupKey
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(groups.indices, id: \.self) { index in
                    let group = groups[index]
                    let selected = group.key == selectedKey
                    let pillTitle = AntigravityUsage.shortGroupName(group.displayName)
                    Button {
                        state.setFocusedAntigravityGroup(group.key)
                    } label: {
                        Text(pillTitle)
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .foregroundStyle(selected ? Theme.textPrimary : Theme.textSecondary)
                            .background(selected ? Color.white.opacity(0.12) : Color.white.opacity(0.04),
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(selected ? Color.white.opacity(0.20) : Theme.stroke, lineWidth: 0.75))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(group.displayName)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }

    private func focusPicker(_ available: [(Provider, WindowKind)]) -> some View {
        let agGroups = state.visibleAntigravityGroups
        return Menu {
            Button {
                state.settings.focusAuto = true   // back to auto-tracking the risk
                state.refresh()
            } label: {
                Label("Auto · most at risk", systemImage: state.settings.focusAuto ? "checkmark" : "wand.and.stars")
            }
            Divider()
            ForEach(available.indices, id: \.self) { i in
                let pair = available[i]
                if pair.0 == .antigravity && agGroups.count > 1 {
                    ForEach(agGroups.indices, id: \.self) { j in
                        let group = agGroups[j]
                        if state.antigravityForecast(groupKey: group.key, window: pair.1) != nil
                            || !state.antigravitySeries(groupKey: group.key, window: pair.1).isEmpty {
                            Button {
                                state.setFocusedAntigravityGroup(group.key, window: pair.1)
                            } label: {
                                Text("\(pair.0.displayName) · \(group.displayName) · \(pair.1.displayName)")
                            }
                        }
                    }
                } else {
                    Button {
                        state.settings.focusAuto = false   // manual pick pins the focus
                        state.settings.focusedProvider = pair.0
                        state.settings.focusedWindow = pair.1
                    } label: {
                        Text("\(pair.0.displayName) · \(pair.1.displayName)")
                    }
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
        if isAntigravityUnavailable, case .unavailable(let message) = state.antigravityDashboardUsage {
            fact(message)
        } else if let forecast {
            VStack(alignment: .leading, spacing: 5) {
                if forecast.isInactiveWindow {
                    fact("No active window")
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        headline(forecast)
                        Spacer(minLength: 6)
                        if provider != .antigravity || forecast.status == .limited
                            || forecast.projectedCurve != nil || forecast.burnRatePercentPerHour != nil {
                            forecast.status.pill
                        }
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) { summaryFacts(forecast) }
                        VStack(alignment: .leading, spacing: 2) { summaryFacts(forecast) }
                    }
                    forecastContext(forecast)
                }
            }
        } else if provider == .antigravity, case .loading = state.antigravityDashboardUsage {
            fact("Checking Antigravity quota…")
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
        } else if provider == .antigravity && forecast.status != .limited {
            VStack(alignment: .leading, spacing: 2) {
                headlineValue("\(state.meter(forecast.currentUsedPercent)) \(state.meterNoun) now", color: Theme.textPrimary)
                fact(series.count <= 1 ? "Building Antigravity history…" : "Not enough activity yet")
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
