import SwiftUI

/// Scenario comparisons for the focused provider.
struct ScenarioCard: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        if let focus = state.dashboardForecastFocus, let forecast = state.forecast(focus.provider, focus.window) {
            scenarioGrid(state.scenarios(focus.provider, window: focus.window), forecast: forecast)
        }
    }

    @ViewBuilder
    private func scenarioGrid(_ scenarios: [ScenarioResult], forecast: ForecastResult) -> some View {
        if !scenarios.isEmpty {
            let scope = switch forecast.windowKind {
            case .sevenDay, .weekly: "this week"
            case .monthly: "this month"
            default: forecast.windowKind.displayName
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("What-ifs · \(scope)")
                        .font(.system(size: 11, weight: .semibold))
                    Spacer(minLength: 4)
                    if let reset = forecast.resetAt {
                        if let out = forecast.runOutAt, out < reset {
                            Text("Current pace: \(TimeFormatting.countdown(reset.timeIntervalSince(out))) early")
                                .font(.monoNumber(10.5, weight: .medium))
                        } else if forecast.runOutAt == nil, let projected = forecast.projectedUsedAtReset, projected < 100 {
                            Text("Current pace reaches reset")
                                .font(.system(size: 10.5))
                        }
                    }
                }
                .foregroundStyle(Theme.textSecondary)
                .accessibilityElement(children: .combine)
                LazyVGrid(columns: [
                    GridItem(.flexible(), spacing: 8),
                    GridItem(.flexible()),
                ], alignment: .leading, spacing: 8) {
                    ForEach(scenarios) { scenario in
                        ScenarioTile(scenario: scenario, forecast: forecast)
                    }
                }
            }
        }
    }
}

/// One comparison with a primary outcome and its estimate source.
private struct ScenarioTile: View {
    @EnvironmentObject var state: AppState
    let scenario: ScenarioResult
    let forecast: ForecastResult

    private var title: String {
        guard let tier = scenario.effortTier else { return scenario.title }
        return tier == "xhigh" ? "Extra-high effort" : "\(tier.capitalized) effort"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            if let time = runOutTiming {
                Text(time)
                    .font(.monoNumber(13, weight: .semibold))
                    .foregroundStyle(Theme.risky)
            } else {
                outcomeLabel
                let detail = comparisonDetail
                if !detail.isEmpty { supportingText(detail) }
            }
            supportingText(scenario.evidenceLabel)
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .glassSurface(cornerRadius: 10)
        .accessibilityElement(children: .combine)
    }

    private var outcomeLabel: some View {
        let label: String
        let color: Color
        switch scenario.limitOutcome {
        case .withinLimit:
            label = "Within limit"
            color = Theme.safe
        case .atLimitAtReset:
            label = "At limit at reset"
            color = Theme.watch
        case .runsOutBeforeReset:
            label = "Runs out before reset"
            color = Theme.risky
        case .overLimitByReset:
            label = "Over limit by reset"
            color = Theme.risky
        case .unknown:
            label = "Outcome unavailable"
            color = Theme.textSecondary
        }
        return Text(label)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var runOutTiming: String? {
        guard let out = scenario.runOutAt else { return nil }
        if let reset = forecast.resetAt, out < reset {
            return "\(TimeFormatting.countdown(reset.timeIntervalSince(out))) early"
        }
        return "Est. \(TimeFormatting.clockWithDay(out))"
    }

    private var comparisonDetail: String {
        if case .quotaChange(let change) = scenario.comparison(to: forecast) {
            let points = abs(change).formatted(.number.precision(.fractionLength(0...1)))
            let description = state.settings.showRemaining
                ? (change > 0 ? "more left" : "less left")
                : (change > 0 ? "less used" : "more used")
            return [estimatedOutcome, "\(points) pts \(description)"].compactMap { $0 }.joined(separator: " · ")
        }
        return estimatedOutcome ?? ""
    }

    private var estimatedOutcome: String? {
        guard let projected = scenario.projectedUsedAtReset, projected <= 100 else { return nil }
        return "\(state.meter(projected)) \(state.meterNoun) at reset"
    }

    private func supportingText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9))
            .foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
