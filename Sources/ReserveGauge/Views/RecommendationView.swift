import SwiftUI

struct RecommendationView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        if !state.recommendations.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(state.recommendations.prefix(3)) { rec in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: icon(for: rec.status))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.color(for: rec.status))
                            .frame(width: 14)
                        Text(rec.message)
                            .font(.system(size: 11.5))
                            .foregroundStyle(Theme.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassSurface(cornerRadius: Theme.cardCorner, tint: bannerTint)
        }
    }

    /// Tint the banner to its most severe status so it reads as a warning and
    /// never renders as bright glass with unreadable white text.
    private var bannerTint: Color? {
        let worst = state.recommendations.prefix(3).map(\.status)
            .max { severity($0) < severity($1) }
        guard let worst, worst != .noData, worst != .unknown else { return nil }
        // Always tint (incl. safe -> green) so the banner never renders as bright
        // glass with unreadable white text.
        return Theme.color(for: worst)
    }

    private func severity(_ s: ForecastStatus) -> Int {
        switch s {
        case .noData, .unknown: return 0
        case .safe: return 1
        case .watch: return 2
        case .risky, .limitLikely: return 3
        case .limited: return 4
        }
    }

    private func icon(for status: ForecastStatus) -> String {
        switch status {
        case .safe: return "checkmark.circle.fill"
        case .watch: return "eye.fill"
        case .risky, .limitLikely: return "exclamationmark.triangle.fill"
        case .limited: return "xmark.octagon.fill"
        case .noData, .unknown: return "info.circle.fill"
        }
    }
}
