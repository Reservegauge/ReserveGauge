import Foundation

/// Builds the compact menu bar title text from current forecasts + settings.
@MainActor
enum MenuBarTitleBuilder {

    static func title(state: AppState) -> String {
        guard state.settings.menuBarDisplayMode.showsText else { return "" }

        let providers = state.sortedEnabledProviders
        // "Connected" = has data in either window (matches PopoverView). Filtering
        // on the 5h alone would drop a provider the selected window can render.
        let connected = providers.filter { activePrimary(state, $0) != nil || state.longForecast($0) != nil }

        guard !connected.isEmpty else { return "AI —" }

        switch state.settings.menuBarDisplayMode {
        case .iconOnly:  return ""
        case .compact:   return compact(state, connected)
        case .forecast:  return forecast(state, connected)
        case .providerFocus: return providerFocus(state, connected)
        case .minimal:   return minimal(state, connected)
        case .auto:      return auto(state, connected)
        }
    }

    private static func activePrimary(_ state: AppState, _ provider: Provider) -> ForecastResult? {
        guard let value = state.primaryForecast(provider), !value.isInactiveWindow else { return nil }
        return value
    }

    /// The forecast for the window the user picked for the menu bar (5-hour or
    /// weekly). Falls back to the 5-hour window if a provider has no long window.
    private static func windowForecast(_ state: AppState, _ p: Provider) -> ForecastResult? {
        state.settings.menuBarWindow == .fiveHour
            ? (activePrimary(state, p) ?? state.longForecast(p))
            : (state.longForecast(p) ?? activePrimary(state, p))
    }

    // "AI  C 98% · Cl 58%"  (reserve) or used, per setting
    private static func compact(_ state: AppState, _ providers: [Provider]) -> String {
        let parts = providers.compactMap { p -> String? in
            guard let f = windowForecast(state, p) else { return nil }
            return "\(p.shortToken) \(state.meter(f.currentUsedPercent))"
        }
        return parts.isEmpty ? "AI —" : "AI  " + parts.joined(separator: " · ")
    }

    // "AI  Watch" / "AI  1h left"
    private static func forecast(_ state: AppState, _ providers: [Provider]) -> String {
        let now = Date()
        let worst = providers
            .flatMap { [activePrimary(state, $0), state.longForecast($0)].compactMap { $0 } }
            .max {
                if $0.status.severity != $1.status.severity { return $0.status.severity < $1.status.severity }
                let left = $0.runOutAt ?? $0.estimatedTimeToLimit.map { now.addingTimeInterval($0) } ?? .distantFuture
                let right = $1.runOutAt ?? $1.estimatedTimeToLimit.map { now.addingTimeInterval($0) } ?? .distantFuture
                return left > right
            }
        guard let worst else { return "AI —" }
        if worst.status == .limitLikely, let ttl = worst.estimatedTimeToLimit {
            return "AI  \(TimeFormatting.countdown(ttl)) left"
        }
        return "AI  \(worst.status.pillLabel)"
    }

    // "Codex 98% · W 38%"
    private static func providerFocus(_ state: AppState, _ providers: [Provider]) -> String {
        let p = providers.first(where: { $0 == state.settings.focusedProvider }) ?? providers[0]
        guard let primary = activePrimary(state, p) else {
            guard let long = state.longForecast(p) else { return "AI —" }
            return "\(p.displayName) \(long.windowKind.displayName) \(state.meter(long.currentUsedPercent))"
        }
        var s = "\(p.displayName) \(state.meter(primary.currentUsedPercent))"
        if let long = state.longForecast(p) {
            s += " · \(long.windowKind.displayName) \(state.meter(long.currentUsedPercent))"
        }
        return s
    }

    // "AI 98/58/0" — one number per provider, in order. A provider whose fetch
    // is failing keeps showing its last number; the card carries the staleness.
    private static func minimal(_ state: AppState, _ providers: [Provider]) -> String {
        let nums = providers.compactMap { p in
            windowForecast(state, p).map {
                state.meter($0.currentUsedPercent).replacingOccurrences(of: "%", with: "")
            }
        }
        return nums.isEmpty ? "AI —" : "AI " + nums.joined(separator: "/")
    }

    // Auto: compact when healthy, forecast/risk message when any provider risky.
    private static func auto(_ state: AppState, _ providers: [Provider]) -> String {
        let anyRisky = providers
            .flatMap { [activePrimary(state, $0), state.longForecast($0)].compactMap { $0 } }
            .contains { $0.status.severity >= ForecastStatus.risky.severity }
        if anyRisky { return forecast(state, providers) }
        return providers.count == 1 ? providerFocus(state, providers) : compact(state, providers)
    }

    /// SF Symbol reflecting the global status, shown alongside the title. The
    /// brand is a forecast chart, so the menu-bar glyph is a line chart (the
    /// monochrome template equivalent of the app icon); a warning triangle once
    /// the limit is actually reached.
    static func symbol(for status: ForecastStatus) -> String {
        switch status {
        case .limited: return "exclamationmark.triangle.fill"
        default: return "chart.line.uptrend.xyaxis"
        }
    }
}
