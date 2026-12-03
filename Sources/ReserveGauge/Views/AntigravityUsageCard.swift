import SwiftUI

struct AntigravityUsageCard: View {
    let usage: AntigravityUsage
    let showRemaining: Bool
    var freshness: String? = nil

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
                                    bucketRow(bucket, now: now)
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func status(_ message: String) -> some View {
        Text(message)
            .font(.system(size: 11))
            .foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func bucketRow(_ bucket: AntigravityUsage.Bucket, now: Date) -> some View {
        let value = showRemaining ? bucket.remaining : 1 - bucket.remaining
        let active = bucket.isCurrent(at: now)
        let limited = active && bucket.remaining == 0
        let percent = value.formatted(.percent.precision(.fractionLength(0...1)))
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
                    Text(showRemaining ? "left" : "used")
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
                    let time = TimeFormatting.clockWithDay(reset)
                    Label(time, systemImage: "clock")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.textSecondary)
                        .accessibilityLabel("Resets \(time)")
                }
            }
            if active {
                UsageBar(used: value * 100, color: Theme.quotaTint(for: .antigravity), roundedFill: true)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
