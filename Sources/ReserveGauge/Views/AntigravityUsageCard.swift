import SwiftUI

struct AntigravityUsageCard: View {
    let usage: AntigravityUsage
    let showRemaining: Bool

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                Text("Google Antigravity")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                switch usage {
                case .loading:
                    status("Checking quota…")
                case .unavailable(let message):
                    status(message)
                case .current(let groups):
                    ForEach(groups) { group in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(group.name)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Theme.textPrimary)
                            ForEach(group.buckets) { bucket in
                                bucketRow(bucket)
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

    private func bucketRow(_ bucket: AntigravityUsage.Bucket) -> some View {
        let value = showRemaining ? bucket.remaining : 1 - bucket.remaining
        let active = bucket.reset.map { $0 > Date() } ?? true
        let percent = value.formatted(.percent.precision(.fractionLength(0...1)))
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(bucket.window.label)
                Spacer()
                if let reset = bucket.reset {
                    Text(active ? "Resets \(TimeFormatting.clockWithDay(reset))" : "Awaiting quota refresh")
                }
                if active {
                    Text(showRemaining ? "\(percent) left" : "\(percent) used").monospacedDigit()
                }
            }
            .font(.system(size: 10))
            .foregroundStyle(Theme.textSecondary)
            if active {
                UsageBar(used: value * 100, color: Theme.accent, height: 5)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
