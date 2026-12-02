import SwiftUI

struct ProviderSummaryCard: View {
    @EnvironmentObject var state: AppState
    var provider: Provider

    private var five: ForecastResult? { state.primaryForecast(provider) }
    private var long: ForecastResult? { state.longForecast(provider) }
    /// The pill reflects the WORST window so it can't say "Safe" while the weekly
    /// is set to run out before reset.
    private var cardStatus: ForecastStatus? {
        [five?.status, long?.status, sonnet?.status].compactMap { $0 }.max { $0.severity < $1.severity }
    }
    private var snapshot: UsageSnapshot? { five.flatMap { state.latestSnapshot(provider, $0.windowKind) } }
    private var longSnapshot: UsageSnapshot? { long.flatMap { state.latestSnapshot(provider, $0.windowKind) } }
    /// Team plans expose a separate weekly for whichever model Anthropic singles
    /// out (Sonnet, Fable, …), mapped to .weekly on top of the all-models 7d —
    /// show it so the card mirrors the account panel.
    private var sonnet: ForecastResult? {
        guard provider == .claude, long?.windowKind != .weekly else { return nil }
        return state.forecast(.claude, .weekly)
    }
    private var sonnetSnapshot: UsageSnapshot? { state.latestSnapshot(.claude, .weekly) }

    /// Run-out info on its OWN line so the outlook never wraps mid-phrase:
    /// "runs out Wed 01:01 · 1d 5h early". Indented to align under the text.
    @ViewBuilder
    private func runOutLine(_ out: Date, reset: Date?) -> some View {
        let early = (reset.map { $0 > out ? " · \(TimeFormatting.countdown($0.timeIntervalSince(out))) early" : "" }) ?? ""
        Text("runs out \(TimeFormatting.clockWithDay(out))\(early)")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(Theme.risky)
            .padding(.leading, 17)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Caption under a team/enterprise Claude card. Honest about what's tracked:
    /// the personal allocation when the seat has a per-user tier, otherwise that
    /// estimates aren't available at all.
    private var pooledDisclaimer: String {
        if ClaudeOAuthUsage.forecastsReliable {
            let tier = ClaudeOAuthUsage.personalTierLabel.map { " (\($0))" } ?? ""
            return "Tracking your personal Claude Code allocation\(tier). If your team also caps a shared pool, that total isn't shown here."
        }
        return "Estimates unavailable: this team plan doesn't expose your individual Claude Code usage to the app."
    }

    /// "Resets banked: 2 · expires 12 Jul, 28 Jul" — your saved Codex rate-limit
    /// resets, each with its own expiry. Auto-redeem when you next hit a limit.
    @ViewBuilder
    private func resetCreditsRow(_ rc: CodexResetCredits) -> some View {
        let dates = rc.expiries.map { TimeFormatting.dayMonth($0) }
        let expiry = dates.isEmpty ? "" : " · expires \(dates.joined(separator: ", "))"
        HStack(spacing: 5) {
            Image(systemName: "arrow.clockwise.circle")
                .font(.system(size: 10))
                .foregroundStyle(Theme.textTertiary)
            Text("Resets banked: \(rc.availableCount)\(expiry)")
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.textSecondary)
                .help("Saved Codex rate-limit resets. They're used automatically when you next hit your limit.")
            Spacer()
        }
        .padding(.leading, 2)
    }

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                header
                if let reason = state.quotaUnavailableReasons[provider] {
                    Text(reason)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let five {
                    if five.isInactiveWindow {
                        HStack {
                            Text("5h").frame(width: 48, alignment: .leading)
                            Text("No active window")
                            Spacer()
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textSecondary)
                    } else {
                        usageRow(label: snapshot?.windowLabel ?? five.windowKind.displayName, forecast: five, showProjection: true)
                        fiveHourOutlook
                    }
                }
                if let long {
                    usageRow(label: longSnapshot?.windowLabel ?? long.windowKind.displayName, forecast: long, showProjection: false)
                    weeklyOutlook
                    // Keep the model-specific crossing beside its own quota.
                    if let sonnet {
                        usageRow(label: sonnetSnapshot?.limitName ?? "Model", forecast: sonnet, showProjection: false)
                        if let out = sonnet.runOutAt { runOutLine(out, reset: sonnet.resetAt) }
                    }
                }
                if provider == .codex, let rc = state.codexResetCredits, rc.availableCount > 0 {
                    resetCreditsRow(rc)
                }
                if provider == .claude, ClaudeOAuthUsage.isPooledAccount {
                    Text(pooledDisclaimer)
                        .font(.system(size: 9.5))
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(provider.displayName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                    if provider == .claude, ClaudeOAuthUsage.isPooledAccount {
                        Text(ClaudeOAuthUsage.personalTierLabel.map { "Team · \($0)" } ?? "Team")
                            .font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 5).padding(.vertical, 1.5)
                            .background(Color.white.opacity(0.10), in: Capsule())
                            .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                if let fresh = state.freshnessLabel(provider) {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(fresh == "live" ? Theme.safe : Theme.textTertiary)
                            .frame(width: 5, height: 5)
                        Text(fresh == provider.readModeShort ? fresh : "\(fresh) · \(provider.readModeShort)")
                            .font(.system(size: 9.5))
                            .foregroundStyle(Theme.textTertiary)
                    }
                    .help(provider.readModeNote)
                }
            }
            Spacer()
            if let cardStatus {
                cardStatus.pill
            }
        }
    }

    private func usageRow(label: String, forecast: ForecastResult, showProjection: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                    .fixedSize()
                    .frame(width: 48, alignment: .leading)
                Text(state.meter(forecast.currentUsedPercent))
                    .font(.monoNumber(13, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .contentTransition(.numericText())
                    .animation(.snappy(duration: 0.35), value: forecast.currentUsedPercent)
                Text(state.meterNoun)
                    .font(.system(size: 9.5))
                    .foregroundStyle(Theme.textTertiary)
                Spacer()
                if let phrase = TimeFormatting.resetPhrase(forecast.resetAt) {
                    let countdown = forecast.timeUntilReset.map { " (\(TimeFormatting.countdown($0)))" } ?? ""
                    Label(phrase.replacingOccurrences(of: "resets ", with: "") + countdown, systemImage: "clock")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.textSecondary)
                        .labelStyle(.titleAndIcon)
                        .help("Resets \(forecast.timeUntilReset.map(TimeFormatting.countdown) ?? "—") from now")
                } else if let reset = forecast.timeUntilReset {
                    Label(TimeFormatting.countdown(reset), systemImage: "clock")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.textSecondary)
                        .labelStyle(.titleAndIcon)
                }
            }
            UsageBar(
                used: state.meterValue(forecast.currentUsedPercent),
                projected: forecast.projectedUsedAtReset.map { state.meterValue($0) },
                color: Theme.color(for: forecast.status)
            )
        }
    }

    /// 5h "where is this window heading" line. Shown when the window is at-risk
    /// (so a "Limit likely" pill always has an explanation) OR when actively
    /// burning enough to move the projection. Hidden only for a calm, idle safe
    /// window where "~100% left at reset" would be noise.
    @ViewBuilder
    private var fiveHourOutlook: some View {
        if let five, five.status != .limited, five.status != .noData, five.currentUsedPercent < 100, let projected = five.projectedUsedAtReset {
            let atRisk = five.status != .safe && five.status != .noData
            let movingFast = (five.burnRatePercentPerHour ?? 0) > 0.5
                && abs(projected - five.currentUsedPercent) >= 3
            if atRisk || movingFast || five.usesRecentDailyPace {
            let safe = five.status == .safe
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Image(systemName: safe ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.color(for: five.status))
                    Text("\(safe ? "On track: " : "")approx \(state.meter(projected, allowNegative: true)) \(state.meterNoun) at reset")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(safe ? Theme.textSecondary : Theme.color(for: five.status))
                        .fixedSize()
                    Spacer()
                }
                dailyPaceContext(five)
                if let out = five.runOutAt { runOutLine(out, reset: five.resetAt) }
            }
            .padding(.leading, 2)
            }
        }
    }

    @ViewBuilder
    private func dailyPaceContext(_ forecast: ForecastResult) -> some View {
        if forecast.usesRecentDailyPace, let usual = forecast.usualProjectedUsedAtReset {
            Text("If recent daily pace continues")
                .font(.system(size: 10)).foregroundStyle(Theme.textSecondary)
            Text("\(forecast.baselineLabel): approx \(state.meter(usual, allowNegative: true)) \(state.meterNoun) at reset")
                .font(.system(size: 10)).foregroundStyle(Theme.textTertiary)
        }
    }

    /// Answers "at this rate, will I stay within the weekly limit at reset?"
    /// Uses the SAME basis-driven projection as the chart card so the two agree.
    @ViewBuilder
    private var weeklyOutlook: some View {
        if let long, long.status != .limited, long.status != .noData, let projected = long.projectedUsedAtReset {
            let safe = long.status == .safe
            let smart = state.settings.forecastBasis == .smart
            let usageAheadOfUsual = smart
                && state.calibrated[provider]?.quotaEvidenceStart != nil
                && (state.calibrated[provider]?.usageAheadOfUsual ?? false)
            // Show the projected reserve at reset, negative if over budget (e.g.
            // "-8% left at reset") so easing off visibly climbs back toward 0.
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Image(systemName: safe ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.color(for: long.status))
                    Text("\(safe ? "On track: " : "")approx \(state.meter(projected, allowNegative: true)) \(state.meterNoun) at reset")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(safe ? Theme.textSecondary : Theme.risky)
                    // Keep the actionable note when this week's observed quota use
                    // is ahead of the usual profile.
                    if usageAheadOfUsual {
                        HStack(spacing: 2) {
                            Image(systemName: "arrow.up.right").font(.system(size: 8.5, weight: .bold))
                            Text("· usage ahead of usual")
                        }
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.watch)
                    }
                    Spacer()
                }
                dailyPaceContext(long)
                if let out = long.runOutAt { runOutLine(out, reset: long.resetAt) }   // only if the 7d itself crosses
            }
            .padding(.leading, 2)
        }
    }
}
