import SwiftUI

struct ProviderSummaryCard: View {
    @EnvironmentObject var state: AppState
    var provider: Provider

    private var displayProvider: DisplayProvider? { DisplayProvider(rawValue: provider.rawValue) }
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

    /// Keep the estimated run-out and its distance from the reset together.
    @ViewBuilder
    private func runOutLine(_ out: Date, reset: Date?) -> some View {
        let early = (reset.map { $0 > out ? " · \(TimeFormatting.countdown($0.timeIntervalSince(out))) early" : "" }) ?? ""
        Text("Runs out \(TimeFormatting.clockWithDay(out))\(early)")
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(Theme.risky)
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

    @ViewBuilder
    private func resetCreditsRow(_ text: String, help: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: "arrow.clockwise.circle")
                .font(.system(size: 10))
                .foregroundStyle(Theme.textTertiary)
            Text(text)
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .help(help)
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
                    let dates = rc.expiries.map(TimeFormatting.dayMonthTime)
                    let expiry = dates.isEmpty ? "" : " · expires \(dates.joined(separator: ", "))"
                    resetCreditsRow("Resets banked: \(rc.availableCount)\(expiry)",
                                    help: "Saved Codex rate-limit resets. They're used automatically when you next hit your limit.")
                }
                if provider == .claude {
                    let grants = state.claudeResetGrants
                    if !grants.isEmpty {
                        let count = grants.reduce(0) { $0 + $1.count }
                        let expiries = grants.compactMap { grant in
                            grant.expiresAt.map {
                                let time = TimeFormatting.dayMonthTime($0)
                                if grants.count == 1 { return "expires \(time)" }
                                return "\(grant.count) \(grant.count == 1 ? "expires" : "expire") \(time)"
                            }
                        }
                        let detail = expiries.isEmpty ? "" : " · \(expiries.joined(separator: ", "))"
                        resetCreditsRow("Resets banked: \(count)\(detail)",
                                        help: "Use available resets in Claude under Settings, then Usage.")
                    }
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
            if let displayProvider {
                ProviderCardMark(provider: displayProvider)
                    .padding(.top, 1)
            }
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
                    ProviderReadingLabel(freshness: fresh, source: provider.readModeShort)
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
                color: displayProvider.map(Theme.quotaTint(for:)) ?? Theme.neutral
            )
        }
    }

    /// A calm short window can omit its projection when the quota barely moves.
    @ViewBuilder
    private var fiveHourOutlook: some View {
        if let five, five.status != .limited, five.status != .noData,
           five.currentUsedPercent < 100, let projected = five.projectedUsedAtReset {
            let movingFast = (five.burnRatePercentPerHour ?? 0) > 0.5
                && abs(projected - five.currentUsedPercent) >= 3
            if five.status != .safe || movingFast || five.usesRecentDailyPace {
                outlook(five, projected: projected)
            }
        }
    }

    @ViewBuilder
    private var weeklyOutlook: some View {
        if let long, long.status != .limited, long.status != .noData,
           let projected = long.projectedUsedAtReset {
            let calibration = state.calibrated[provider]
            let aheadOfUsual = state.settings.forecastBasis == .smart
                && calibration?.quotaEvidenceStart != nil && calibration?.usageAheadOfUsual == true
            outlook(long, projected: projected)
                .help(aheadOfUsual ? "Usage is ahead of your usual pace" : "")
        }
    }

    private func outlook(_ forecast: ForecastResult, projected: Double) -> some View {
        Group {
            if let out = forecast.runOutAt {
                runOutLine(out, reset: forecast.resetAt)
            } else {
                Text(projected > 100 ? "Limit likely before reset" : "Approx. \(state.meter(projected)) \(state.meterNoun) at reset")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(forecast.status == .safe ? Theme.textSecondary : Theme.color(for: forecast.status))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.leading, 2)
    }
}
