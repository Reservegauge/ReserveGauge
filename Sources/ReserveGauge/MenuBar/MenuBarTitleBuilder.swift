import Foundation

struct MenuBarQuotaReading: Identifiable, Equatable {
    let provider: DisplayProvider
    let value: String
    var id: DisplayProvider { provider }
}

/// Builds the menu bar quota display from its own provider selection.
@MainActor
enum MenuBarTitleBuilder {
    private struct Reading {
        let window: WindowKind
        let usedPercent: Double
    }

    private struct Entry {
        let provider: DisplayProvider
        let short: Reading?
        let long: Reading?
        let forecasts: [ForecastResult]

        var isAntigravityLimited: Bool {
            provider == .antigravity && [short, long].compactMap { $0 }.contains { $0.usedPercent == 100 }
        }

        func reading(for window: WindowKind) -> Reading? {
            window == .fiveHour ? (short ?? long) : (long ?? short)
        }
    }

    static func title(state: AppState) -> String {
        presentation(state: state).title
    }

    static func presentation(state: AppState) -> (title: String, providerKey: String?) {
        let mode = state.settings.menuBarDisplayMode
        guard mode.showsText else { return ("", nil) }
        let entries = entries(state)

        switch mode {
        case .iconOnly:
            return ("", nil)
        case .compact, .providerMarks, .stackedProviderMarks, .minimal:
            return numbers(state, entries, labelled: mode != .minimal)
        case .forecast:
            return (outlook(entries), nil)
        case .providerFocus:
            return (focusedEntry(entries, settings: state.settings).map { focused(state, $0) } ?? "AI —", nil)
        case .auto:
            let risky = entries.flatMap(\.forecasts).contains { $0.status.severity >= ForecastStatus.risky.severity }
                || entries.contains(where: \.isAntigravityLimited)
            if risky { return (outlook(entries), nil) }
            if entries.count == 1, let only = entries.first { return (focused(state, only), nil) }
            return numbers(state, entries, labelled: true)
        }
    }

    static func status(state: AppState) -> ForecastStatus {
        let now = Date()
        if state.settings.menuBarDisplayMode == .providerFocus {
            guard let entry = focusedEntry(entries(state), settings: state.settings) else { return .noData }
            return entry.isAntigravityLimited ? .limited : worstForecast([entry])?.status ?? .noData
        }
        let selected = state.settings.menuBarProviders
        let providers = Set(selected.compactMap(\.forecastProvider).filter { $0 != .antigravity })
        if selected.contains(.antigravity),
           entries(state).contains(where: \.isAntigravityLimited) { return .limited }
        var statuses = state.forecasts.values.filter { providers.contains($0.provider) }.map(\.status)
        if selected.contains(.antigravity) {
            statuses.append(contentsOf: state.activeAntigravityMenuForecasts(at: now).map(\.status))
        }
        return statuses.max { $0.severity < $1.severity } ?? .noData
    }

    private static func focusedEntry(_ entries: [Entry], settings: AppSettings) -> Entry? {
        entries.first { $0.provider == settings.selectedMenuBarProvider } ?? entries.first
    }

    private static func entries(_ state: AppState) -> [Entry] {
        let now = Date()
        return state.settings.menuBarProviders.compactMap { item in
            if item == .antigravity {
                if case .current = state.antigravityUsage {
                    let short = state.antigravityUsage.lowestRemaining(in: .fiveHour, now: now)
                    let long = state.antigravityUsage.lowestRemaining(in: .weekly, now: now)
                    guard short != nil || long != nil else { return nil }
                    return Entry(provider: item,
                                 short: short.map { Reading(window: .fiveHour, usedPercent: (1 - $0) * 100) },
                                 long: long.map { Reading(window: .sevenDay, usedPercent: (1 - $0) * 100) },
                                 forecasts: state.activeAntigravityMenuForecasts(at: now))
                }
                if state.hasAntigravityReader { return nil }
            }
            if let provider = item.forecastProvider {
                let short = state.primaryForecast(provider).flatMap {
                    ($0.isInactiveWindow || (item == .antigravity && $0.status == .noData)) ? nil : $0
                }
                let long = state.longForecast(provider).flatMap {
                    (item == .antigravity && $0.status == .noData) ? nil : $0
                }
                guard short != nil || long != nil else { return nil }
                let entryForecasts = item == .antigravity
                    ? state.activeAntigravityMenuForecasts(at: now)
                    : [short, long].compactMap { $0 }
                return Entry(provider: item,
                             short: short.map { Reading(window: $0.windowKind, usedPercent: $0.currentUsedPercent) },
                             long: long.map { Reading(window: $0.windowKind, usedPercent: $0.currentUsedPercent) },
                             forecasts: entryForecasts)
            }
            return nil
        }
    }

    static func quotaReadings(state: AppState) -> [MenuBarQuotaReading] {
        quotaReadings(state, entries(state))
    }

    private static func quotaReadings(_ state: AppState, _ entries: [Entry]) -> [MenuBarQuotaReading] {
        entries.compactMap { entry in
            guard let reading = entry.reading(for: state.settings.menuBarWindow) else { return nil }
            return MenuBarQuotaReading(provider: entry.provider, value: state.meter(reading.usedPercent))
        }
    }

    private static func numbers(_ state: AppState, _ entries: [Entry], labelled: Bool) -> (String, String?) {
        let parts: [(value: String, key: String)] = quotaReadings(state, entries).map { reading in
            if labelled {
                let token = reading.provider.forecastProvider?.shortToken ?? "Ag"
                return ("\(token) \(reading.value)", "\(token) = \(reading.provider.name)")
            }
            return (reading.value.replacingOccurrences(of: "%", with: ""), reading.provider.name)
        }
        guard !parts.isEmpty else { return (labelled ? "AI —" : "—", nil) }
        if labelled {
            return ("AI  " + parts.map(\.value).joined(separator: " · "), parts.map(\.key).joined(separator: " · "))
        }
        let order = parts.map(\.key).joined(separator: ", ")
        return (parts.map(\.value).joined(separator: " · "), "Quota order is \(order)")
    }

    private static func focused(_ state: AppState, _ entry: Entry) -> String {
        let label = entry.provider == .antigravity ? "Antigravity" : entry.provider.name
        let weekly = entry.long.map { "\($0.window.displayName) \(state.meter($0.usedPercent))" }
        guard let short = entry.short else { return weekly.map { "\(label) \($0)" } ?? "AI —" }
        let value = "\(label) \(state.meter(short.usedPercent))"
        return weekly.map { "\(value) · \($0)" } ?? value
    }

    private static func worstForecast(_ entries: [Entry]) -> ForecastResult? {
        let now = Date()
        return entries.flatMap(\.forecasts).max {
            if $0.status.severity != $1.status.severity { return $0.status.severity < $1.status.severity }
            let left = $0.runOutAt ?? $0.estimatedTimeToLimit.map { now.addingTimeInterval($0) } ?? .distantFuture
            let right = $1.runOutAt ?? $1.estimatedTimeToLimit.map { now.addingTimeInterval($0) } ?? .distantFuture
            return left > right
        }
    }

    private static func outlook(_ entries: [Entry]) -> String {
        if entries.contains(where: \.isAntigravityLimited) { return "AI  Limited" }
        guard let worst = worstForecast(entries) else { return "AI —" }
        if worst.status == .limitLikely, let ttl = worst.estimatedTimeToLimit {
            return "AI  \(TimeFormatting.countdown(ttl)) left"
        }
        return "AI  \(worst.status.pillLabel)"
    }

    static func workingProviderMarks(_ readings: [MenuBarQuotaReading], claude: ToolActivity,
                                     codex: ToolActivity, antigravityActive: Bool = false,
                                     enabled: Bool) -> Set<DisplayProvider> {
        guard enabled else { return [] }
        var working: Set<DisplayProvider> = []
        if claude == .working { working.insert(.claude) }
        if codex == .working { working.insert(.codex) }
        if antigravityActive { working.insert(.antigravity) }
        return working.intersection(readings.map(\.provider))
    }

    static func showsIdleSymbol(status: ForecastStatus, hasTitle: Bool) -> Bool {
        status == .limited || !hasTitle
    }

    static func symbol(for status: ForecastStatus) -> String {
        status == .limited ? "exclamationmark.triangle.fill" : "chart.line.uptrend.xyaxis"
    }
}
