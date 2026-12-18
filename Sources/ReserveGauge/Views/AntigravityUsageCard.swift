import SwiftUI

struct AntigravityUsageCard: View {
    let usage: AntigravityUsage
    let showRemaining: Bool
    var freshness: String? = nil
    var forecasts: [AntigravityUsage.BucketKey: ForecastResult] = [:]
    var hiddenPartnerNotice: String? = nil

    var body: some View {
        let now = Date()
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 8) {
                    ProviderCardMark(provider: .antigravity)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(DisplayProvider.antigravity.name)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .accessibilityAddTraits(.isHeader)
                        if let freshness {
                            ProviderReadingLabel(freshness: freshness, source: "CLI")
                                .help("Account quota read by the Antigravity CLI.")
                        }
                    }
                    Spacer()
                    if case .current(let groups) = usage, let status = cardStatus(for: groups, now: now) {
                        status.pill
                    }
                }
                switch usage {
                case .loading:
                    status("Checking quota…")
                case .unavailable(let message):
                    status(message)
                case .current(let groups):
                    ForEach(groups) { group in
                        if group.id != groups.first?.id {
                            Divider().overlay(Theme.divider)
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            Text(group.displayName)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Theme.textPrimary)
                                .accessibilityAddTraits(.isHeader)
                            if group.buckets.count > 1 && group.buckets.allSatisfy({ !$0.isCurrent(at: now) }) {
                                Label("Awaiting 5h and weekly quota refresh", systemImage: "clock")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(Theme.textSecondary)
                            } else {
                                ForEach(group.buckets) { bucket in
                                    bucketRow(group: group, bucket: bucket, now: now)
                                }
                            }
                        }
                    }
                }
                if let hiddenPartnerNotice {
                    Text(hiddenPartnerNotice)
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func bucketForecast(group: AntigravityUsage.Group, bucket: AntigravityUsage.Bucket) -> ForecastResult? {
        forecasts[AntigravityUsage.BucketKey(groupName: group.name, window: bucket.window)]
    }

    private func cardStatus(for groups: [AntigravityUsage.Group], now: Date) -> ForecastStatus? {
        var statuses: [ForecastStatus] = []
        for group in groups {
            for bucket in group.buckets where bucket.isCurrent(at: now) {
                if bucket.remaining == 0 {
                    statuses.append(.limited)
                } else if let forecast = bucketForecast(group: group, bucket: bucket),
                          forecast.status != .noData,
                          forecast.status == .limited || forecast.projectedCurve != nil || forecast.burnRatePercentPerHour != nil {
                    statuses.append(forecast.status)
                }
            }
        }
        return statuses.max { $0.severity < $1.severity }
    }

    private func meter(_ usedPercent: Double) -> String {
        let raw = showRemaining ? (100 - usedPercent) : usedPercent
        return NumberFormatting.percent(max(0, raw))
    }

    private func meterValue(_ usedPercent: Double) -> Double {
        showRemaining ? max(0, 100 - usedPercent) : usedPercent
    }

    private var meterNoun: String { showRemaining ? "left" : "used" }

    private func status(_ message: String) -> some View {
        Text(message)
            .font(.system(size: 11))
            .foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func bucketRow(group: AntigravityUsage.Group, bucket: AntigravityUsage.Bucket, now: Date) -> some View {
        let value = showRemaining ? bucket.remaining : 1 - bucket.remaining
        let active = bucket.isCurrent(at: now)
        let limited = active && bucket.remaining == 0
        let percent = value.formatted(.percent.precision(.fractionLength(0...1)))
        let forecast = bucketForecast(group: group, bucket: bucket)
        let hasProjection = active && (forecast.map {
            $0.status != .limited && $0.status != .noData && ($0.projectedCurve != nil || $0.burnRatePercentPerHour != nil)
        } ?? false)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(bucket.window.label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize()
                    .frame(width: 48, alignment: .leading)
                if active {
                    Text(percent)
                        .font(.monoNumber(13, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .fixedSize()
                    Text(meterNoun)
                        .font(.system(size: 9.5))
                        .foregroundStyle(Theme.textSecondary)
                    if limited {
                        Label {
                            Text("Limit reached")
                                .foregroundStyle(Theme.textPrimary)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(Theme.limited)
                        }
                        .font(.system(size: 10.5))
                    }
                }
                Spacer(minLength: 6)
                if !active {
                    Text("Awaiting quota refresh")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.textSecondary)
                } else if let reset = bucket.reset {
                    let time = TimeFormatting.clockWithDay(reset, now: now)
                    let countdown = TimeFormatting.countdown(reset.timeIntervalSince(now))
                    Label("\(time) (\(countdown))", systemImage: "clock")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.textSecondary)
                        .multilineTextAlignment(.trailing)
                        .accessibilityLabel("Resets \(time), \(countdown) remaining")
                }
            }
            if active {
                UsageBar(used: value * 100,
                         projected: hasProjection ? forecast?.projectedUsedAtReset.map(meterValue) : nil,
                         color: Theme.quotaTint(for: .antigravity))
                    .accessibilityHidden(true)
            }
            if hasProjection, let forecast, let projected = forecast.projectedUsedAtReset {
                let movingFast = (forecast.burnRatePercentPerHour ?? 0) > 0.5
                    && abs(projected - forecast.currentUsedPercent) >= 3
                if bucket.window == .weekly || forecast.status != .safe || movingFast || forecast.usesRecentDailyPace {
                    outlookView(forecast, projected: projected)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func outlookView(_ forecast: ForecastResult, projected: Double) -> some View {
        Group {
            if let out = forecast.runOutAt {
                let early = forecast.resetAt.map { $0 > out ? " · \(TimeFormatting.countdown($0.timeIntervalSince(out))) early" : "" } ?? ""
                Text("Runs out \(TimeFormatting.clockWithDay(out))\(early)")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Theme.risky)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(projected > 100
                     ? "Limit likely before reset"
                     : "Approx. \(meter(projected)) \(meterNoun) at reset")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(forecast.status == .safe ? Theme.textSecondary : Theme.color(for: forecast.status))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.leading, 2)
    }
}
