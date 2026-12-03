import SwiftUI

/// Horizontal scrolling row of scenario "what if" cards for the focused provider.
struct ScenarioCard: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        if let focus = state.dashboardForecastFocus {
            scenarioRow(state.scenarios(focus.provider, window: focus.window), window: focus.window)
        }
    }

    @ViewBuilder
    private func scenarioRow(_ scenarios: [ScenarioResult], window: WindowKind) -> some View {
        if !scenarios.isEmpty {
            let scope = window == .sevenDay || window == .weekly || window == .monthly ? "this week" : window.displayName
            VStack(alignment: .leading, spacing: 6) {
                Text("What-ifs · \(scope)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.textSecondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(scenarios) { scenario in
                            ScenarioTile(scenario: scenario)
                        }
                    }
                }
            }
        }
    }

}

/// One scenario, shared by the live row and isolated native render checks.
struct ScenarioTile: View {
    @EnvironmentObject var state: AppState
    let scenario: ScenarioResult

    var body: some View {
        let s = scenario
        VStack(alignment: .leading, spacing: 5) {
            Text(s.title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
            Text(s.evidenceLabel)
                .font(.system(size: 9))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let proj = s.projectedUsedAtReset {
                let over = proj > 100
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    // Negative when it blows the budget (e.g. "-15% left") so you
                    // can see how badly each setting would overshoot.
                    Text(state.meter(proj, allowNegative: true))
                        .font(.monoNumber(18, weight: .semibold))
                        .foregroundStyle(over ? Theme.risky : Theme.textPrimary)
                    Text(state.meterNoun)
                        .font(.system(size: 9))
                        .foregroundStyle(Theme.textTertiary)
                }
            }
            if let out = s.runOutAt {
                // This setting runs you out before reset — say when.
                Text("runs out approx \(TimeFormatting.clockWithDay(out))")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Theme.risky)
            } else if let saving = s.estimatedSavingPercent, saving > 0.5 {
                Text("saves approx \(NumberFormatting.percent(saving))")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(Theme.safe)
            } else if let cost = s.estimatedSavingPercent, cost < -0.5 {
                Text("costs approx \(NumberFormatting.percent(-cost)) more")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(Theme.watch)
            } else {
                Text("at reset (est.)")
                    .font(.system(size: 9.5))
                    .foregroundStyle(Theme.textTertiary)
            }
        }
        .padding(10)
        .frame(width: 132, alignment: .leading)
        .glassSurface(cornerRadius: 10)
        .help(s.assumptions.joined(separator: "\n"))
    }
}
