import Foundation

/// How the menu bar title renders.
enum MenuBarDisplayMode: String, Codable, CaseIterable, Identifiable {
    case iconOnly
    case auto
    case compact
    case providerMarks
    case stackedProviderMarks
    case forecast
    case providerFocus
    case minimal

    var id: String { rawValue }

    var label: String {
        switch self {
        case .iconOnly: return "Icon only"
        case .auto: return "Auto"
        case .compact: return "Selected providers"
        case .providerMarks: return "Provider marks"
        case .stackedProviderMarks: return "Stacked provider marks"
        case .forecast: return "Status word"
        case .providerFocus: return "Focused provider"
        case .minimal: return "Minimal numbers"
        }
    }

    var detail: String {
        switch self {
        case .iconOnly: return "Just the gauge icon, no text. Narrowest."
        case .auto: return "Percentages when healthy, switches to a status word when at risk."
        case .compact: return "Shows a labelled quota percentage for each provider with readings."
        case .providerMarks: return "Shows each provider’s mark beside its quota percentage."
        case .stackedProviderMarks: return "Puts each provider’s mark above its quota figure."
        case .forecast: return "A status word for the worst provider: Safe / Watch / Risky, or “1h left”."
        case .providerFocus: return "Shows one provider’s five-hour and weekly readings when available."
        case .minimal: return "Shows quota figures in the order listed in the preview."
        }
    }

    var showsText: Bool { self != .iconOnly }
    var showsProviderMarks: Bool { self == .providerMarks || self == .stackedProviderMarks }
}

/// A provider with quota that can be displayed on either surface.
enum DisplayProvider: String, Codable, CaseIterable, Identifiable {
    case codex, claude, grok, copilot, antigravity

    var id: Self { self }
    var forecastProvider: Provider? { Provider(rawValue: rawValue) }
    var name: String { self == .antigravity ? "Google Antigravity" : forecastProvider?.displayName ?? rawValue }
}

enum DashboardSection: String, Codable, CaseIterable, Identifiable {
    case otherAccounts, forecast, scenarios, recommendations, extraUsage, trends, dailyUsage

    var id: Self { self }
    var label: String {
        switch self {
        case .otherAccounts: return "Other accounts"
        case .forecast: return "Forecast"
        case .scenarios: return "What-ifs"
        case .recommendations: return "Recommendations"
        case .extraUsage: return "Extra usage"
        case .trends: return "Trends"
        case .dailyUsage: return "Daily usage"
        }
    }
}

/// Notification thresholds. Each can be toggled independently.
struct NotificationThresholds: Codable, Hashable {
    var fiveHourUsageAbove: Double = 70
    var fiveHourForecastAbove: Double = 90
    var timeToLimitUnderMinutes: Double = 60
    var weeklyProjectedAbove: Double = 100
    var weeklyPaceAbovePoints: Double = 10
}

/// All persisted user settings.
struct AppSettings: Codable, Hashable {
    var enabledProviders: Set<Provider> = [.codex, .claude]
    var showAntigravityUsage = false
    var showAntigravityPartnerModels = false
    var hiddenDashboardProviders: Set<DisplayProvider> = []
    var hiddenDashboardSections: Set<DashboardSection> = []
    var hiddenMenuBarProviders: Set<DisplayProvider> = [.antigravity]
    var menuBarFocusedProvider: DisplayProvider? = .claude

    var trackedDisplayProviders: [DisplayProvider] {
        let providers = Provider.allCases.filter { enabledProviders.contains($0) }
            .compactMap { DisplayProvider(rawValue: $0.rawValue) }
        return showAntigravityUsage && !demoMode ? providers + [.antigravity] : providers
    }

    var dashboardProviders: [DisplayProvider] {
        trackedDisplayProviders.filter { !hiddenDashboardProviders.contains($0) }
    }

    var showsDashboardAgents: Bool {
        activityOrbEnabled && showAgentsInApp && !dashboardProviders.isEmpty
    }

    var menuBarProviders: [DisplayProvider] {
        trackedDisplayProviders.filter { !hiddenMenuBarProviders.contains($0) }
    }

    var selectedMenuBarProvider: DisplayProvider? {
        let choices = menuBarProviders
        if let provider = menuBarFocusedProvider, choices.contains(provider) { return provider }
        return choices.first
    }
    var forecastBasis: ForecastBasis = .smart   // project from real usage history by default
    var menuBarDisplayMode: MenuBarDisplayMode = .iconOnly


    var notificationsEnabled: Bool = false
    var notificationThresholds: NotificationThresholds = .init()
    var notificationCooldownMinutes: Double = 30
    /// Alerts are muted until this moment ("done for the day" / snooze). nil = active.
    var notificationsSnoozedUntil: Date?
    /// Notify when a usage window resets (limit refreshed → fresh capacity).
    var notifyOnReset: Bool = true
    /// Notify on usage/pace/forecast/budget thresholds and the weekly recap.
    /// Independent of `notifyOnReset` so you can have reset-only alerts.
    var notifyUsageWarnings: Bool = true
    /// Warn when Claude overage (extra-usage) spend crosses this £ budget. 0 = off.
    var extraUsageBudgetGBP: Double = 0

    var startAtLogin: Bool = false
    var retentionDays: Int = 30

    var demoMode: Bool = false
    var hasOnboarded: Bool = false
    /// Legacy conversion state retained for settings-file compatibility.
    var trialEndUpsellShown: Bool = false
    var trialReminderDone: Bool = false
    var cutoffCardShownResetAt: Date?
    var cutoffCardShowCount: Int = 0


    /// Show remaining ("reserve") rather than used percentages, to match the
    /// app's name and providers like Codex which display remaining.
    var showRemaining: Bool = true

    /// Show estimated spend in GBP (true) or USD (false).
    var currencyGBP: Bool = true

    /// Free tier: hide the blurred Pro forecast preview for a clean, complete-
    /// feeling free view (current usage + resets + history). On by default so the
    /// free app never looks crippled; upgrade stays reachable from the footer.
    /// Free users can switch it off to peek at the Pro forecast. No effect once
    /// licensed/in trial.
    var hideProPreview: Bool = true

    /// The provider+window the popover currently focuses in the chart.
    var focusedProvider: Provider = .claude
    var focusedWindow: WindowKind = .fiveHour
    /// When true, Focus auto-tracks the most at-risk window (soonest to run out).
    /// Set false when the user manually pins a focus.
    var focusAuto: Bool = true

    /// Which window the numeric menu-bar modes (Minimal, Both providers, Auto)
    /// report: the 5-hour window or the weekly window. Kept separate from
    /// `focusedWindow`, which auto-tracks the most urgent window in the popover
    /// and would otherwise make the menu bar number jump around.
    var menuBarWindow: WindowKind = .fiveHour

    /// Stored backup of a previous Claude statusLine command, if ReserveGauge
    /// installed its bridge over an existing one. Used to restore on uninstall.
    var previousClaudeStatusLineCommand: String?
    var claudeBridgeInstalled: Bool = false

    /// Show the spinning activity orb in the menu bar (Claude/Codex working) and
    /// fire a notification when a task finishes. Installs the activity hooks.
    /// Off by default; enabling it in Settings is the explicit consent to add
    /// the removable hooks.
    var activityOrbEnabled: Bool = false

    /// Whether we've shown the one-time "enable the activity orb?" consent. Set
    /// once the user has answered, or once they toggle the setting themselves.
    var activityHooksPrompted: Bool = false

    /// Show the "Agents" panel (live running agents) at the top of the popover.
    /// Only relevant while `activityOrbEnabled` (it needs the same hooks/data).
    var showAgentsInApp: Bool = true

    /// Show estimated $/£ spend (today, 30 days, per-provider weekly) in the
    /// Daily usage card. Off hides all spend figures for anyone who'd rather
    /// not see a dollar amount attached to their usage.
    var showSpendTracking: Bool = true

    static let `default` = AppSettings()

    init() {}

    /// Resilient decode: every key falls back to its default if missing or
    /// malformed, so adding a new field never wipes a user's saved settings on
    /// update (a strict synthesized decode would fail the whole file).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let def = AppSettings()
        func g<T: Decodable>(_ k: CodingKeys, _ fallback: T) -> T {
            ((try? c.decodeIfPresent(T.self, forKey: k)) ?? nil) ?? fallback
        }
        enabledProviders = g(.enabledProviders, def.enabledProviders).intersection(Provider.supported)
        showAntigravityUsage = g(.showAntigravityUsage, def.showAntigravityUsage)
        showAntigravityPartnerModels = g(.showAntigravityPartnerModels, def.showAntigravityPartnerModels)
        hiddenDashboardProviders = g(.hiddenDashboardProviders, def.hiddenDashboardProviders)
        hiddenDashboardSections = g(.hiddenDashboardSections, def.hiddenDashboardSections)
        hiddenMenuBarProviders = g(.hiddenMenuBarProviders, def.hiddenMenuBarProviders)
        forecastBasis = g(.forecastBasis, def.forecastBasis)
        menuBarDisplayMode = g(.menuBarDisplayMode, def.menuBarDisplayMode)
        notificationsEnabled = g(.notificationsEnabled, def.notificationsEnabled)
        notificationThresholds = g(.notificationThresholds, def.notificationThresholds)
        notificationCooldownMinutes = g(.notificationCooldownMinutes, def.notificationCooldownMinutes)
        notificationsSnoozedUntil = (try? c.decodeIfPresent(Date.self, forKey: .notificationsSnoozedUntil)) ?? nil
        notifyOnReset = g(.notifyOnReset, def.notifyOnReset)
        notifyUsageWarnings = g(.notifyUsageWarnings, def.notifyUsageWarnings)
        extraUsageBudgetGBP = g(.extraUsageBudgetGBP, def.extraUsageBudgetGBP)
        startAtLogin = g(.startAtLogin, def.startAtLogin)
        retentionDays = g(.retentionDays, def.retentionDays)
        demoMode = g(.demoMode, def.demoMode)
        hasOnboarded = g(.hasOnboarded, def.hasOnboarded)
        trialEndUpsellShown = g(.trialEndUpsellShown, def.trialEndUpsellShown)
        trialReminderDone = g(.trialReminderDone, def.trialReminderDone)
        cutoffCardShownResetAt = (try? c.decodeIfPresent(Date.self, forKey: .cutoffCardShownResetAt)) ?? nil
        cutoffCardShowCount = g(.cutoffCardShowCount, def.cutoffCardShowCount)
        showRemaining = g(.showRemaining, def.showRemaining)
        currencyGBP = g(.currencyGBP, def.currencyGBP)
        hideProPreview = g(.hideProPreview, def.hideProPreview)
        focusedProvider = g(.focusedProvider, def.focusedProvider)
        menuBarFocusedProvider = g(.menuBarFocusedProvider, DisplayProvider(rawValue: focusedProvider.rawValue))
        focusedWindow = g(.focusedWindow, def.focusedWindow)
        focusAuto = g(.focusAuto, def.focusAuto)
        menuBarWindow = g(.menuBarWindow, def.menuBarWindow)
        previousClaudeStatusLineCommand = (try? c.decodeIfPresent(String.self, forKey: .previousClaudeStatusLineCommand)) ?? nil
        claudeBridgeInstalled = g(.claudeBridgeInstalled, def.claudeBridgeInstalled)
        activityOrbEnabled = g(.activityOrbEnabled, def.activityOrbEnabled)
        activityHooksPrompted = g(.activityHooksPrompted, def.activityHooksPrompted)
        showAgentsInApp = g(.showAgentsInApp, def.showAgentsInApp)
        showSpendTracking = g(.showSpendTracking, def.showSpendTracking)
    }
}
