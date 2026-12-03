import Foundation

/// Generates effort/provider-aware recommendations from forecasts + pace.
enum RecommendationEngine {

    struct Input {
        var provider: Provider
        var fiveHour: ForecastResult?
        var longWindow: ForecastResult?    // weekly / 7-day / monthly
        var pace: PaceResult?
        var snapshot: UsageSnapshot?
    }

    static func recommendations(for inputs: [Input]) -> [Recommendation] {
        var recs: [Recommendation] = []

        for input in inputs {
            recs.append(contentsOf: perProvider(input))
        }

        // Cross-provider: suggest the one with more 5h headroom when another is tight.
        if inputs.count >= 2 {
            let ranked = inputs.compactMap { i -> (Provider, Double, ForecastStatus)? in
                guard let f = i.fiveHour else { return nil }
                return (i.provider, f.currentRemainingPercent, f.status)
            }
            if let tight = ranked.first(where: { $0.2.severity >= ForecastStatus.risky.severity }),
               let best = ranked.max(by: { $0.1 < $1.1 }), best.0 != tight.0,
               best.1 - tight.1 > 15 {
                recs.append(Recommendation(
                    provider: best.0,
                    status: .safe,
                    message: "\(best.0.displayName) has more headroom right now. Consider it for routine edits."
                ))
            }
        }

        // Keep urgent advice inside the dashboard's three-row limit. Preserve
        // provider order for ties so unchanged readings do not shuffle the rows.
        return recs.enumerated().sorted {
            $0.element.status.severity == $1.element.status.severity
                ? $0.offset < $1.offset
                : $0.element.status.severity > $1.element.status.severity
        }.map(\.element)
    }

    struct DashboardGroup: Identifiable {
        let recommendation: Recommendation
        var providers: [Provider]

        var id: String { recommendation.id }
    }

    /// Preserve severity order while merging the same action across providers.
    static func dashboardGroups(for recommendations: [Recommendation]) -> [DashboardGroup] {
        var groups: [DashboardGroup] = []
        for rec in recommendations {
            if let action = rec.dashboardAction, let provider = rec.provider,
               let index = groups.firstIndex(where: {
                   $0.recommendation.status == rec.status && $0.recommendation.dashboardAction == action
               }) {
                if !groups[index].providers.contains(provider) { groups[index].providers.append(provider) }
            } else {
                groups.append(.init(recommendation: rec, providers: rec.provider.map { [$0] } ?? []))
            }
        }
        return groups
    }

    private static func perProvider(_ input: Input) -> [Recommendation] {
        var recs: [Recommendation] = []
        let name = input.provider.displayName

        // Weekly is usually the binding window; lead with it.
        if let w = input.longWindow, w.status == .limited {
            let period = w.windowKind == .monthly ? "monthly" : "weekly"
            let reset = w.resetAt.map { " Resets \(TimeFormatting.clockWithDay($0))." } ?? ""
            recs.append(.init(provider: input.provider, status: .limited,
                message: "\(name) \(period) limit reached." + reset))
        } else if let w = input.longWindow, let remain = w.projectedRemainingAtReset {
            let r = NumberFormatting.percent(remain)
            let period = w.windowKind == .monthly ? "monthly" : "weekly"
            switch w.status {
            case .safe:
                recs.append(.init(provider: input.provider, status: .safe,
                    message: "\(name) is on track: about \(r) of your \(period) left at reset (est.)."))
            case .watch:
                recs.append(.init(provider: input.provider, status: .watch,
                    message: "\(name) \(period) is getting tight, ~\(r) left at reset. Ease off for routine work.",
                    dashboardAction: "Use lower effort for routine work."))
            case .risky, .limitLikely:
                recs.append(.init(provider: input.provider, status: .risky,
                    message: "\(name) \(period) will run out before reset at this pace. Lower effort or slow down.",
                    dashboardAction: "Lower effort or slow down to reach reset."))
            case .limited, .noData, .unknown:
                break
            }
        }

        // 5h only matters when it's itself a concern (it resets often).
        if let f = input.fiveHour {
            switch f.status {
            case .watch:
                recs.append(.init(provider: input.provider, status: .watch,
                    message: "\(name) is near its 5h cap. Lower effort for routine edits."))
            case .risky:
                recs.append(.init(provider: input.provider, status: .risky,
                    message: "\(name) 5h is risky. Lower effort or switch provider for routine edits."))
            case .limitLikely:
                let t = TimeFormatting.countdown(f.estimatedTimeToLimit)
                recs.append(.init(provider: input.provider, status: .limitLikely,
                    message: "\(name) may hit the 5h limit in ~\(t). Save it for complex work."))
            case .limited:
                recs.append(.init(provider: input.provider, status: .limited,
                    message: "\(name) hit the 5h limit." + (f.resetAt.map { " Resets \(TimeFormatting.clockWithDay($0))." } ?? "")))
            case .safe, .noData, .unknown:
                break
            }
        }

        return recs
    }
}
