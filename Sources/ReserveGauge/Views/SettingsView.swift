import SwiftUI
import AppKit
import UserNotifications

struct SettingsView: View {
    @EnvironmentObject var state: AppState
    var onBack: () -> Void

    @State private var confirmingHistoryReset = false
    @State private var historyResetFailed = false
    @State private var historyExportFailed = false
    @State private var bridgeMessage: String?
    @State private var notificationPermission: UNAuthorizationStatus?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().overlay(Theme.divider)
            GlassScroll {
                VStack(alignment: .leading, spacing: 14) {
                    providersSection
                    displaySection
                    generalSection
                    forecastSection
                    notificationsSection
                    if SourceDistribution.allowsBundledIntegrations {
                        activitySection
                        claudeSection
                    }
                    codexSection
                    comingSoonSection
                    dataSection
                    feedbackSection
                    diagnosticsSection
                }
                .padding(14)
            }
        }
        .frame(width: Theme.popoverWidth, height: Theme.popoverHeight)
        .alert("Reset history?", isPresented: $confirmingHistoryReset) {
            Button("Cancel", role: .cancel) {}
            Button("Export CSV", action: exportHistory)
            Button("Reset history", role: .destructive) {
                historyResetFailed = !state.resetLocalHistory()
            }
        } message: {
            Text("This clears saved quota readings and forecast history on this Mac. Your provider session history stays in place.")
        }
        .onAppear {
            state.refreshConnections()
            UNUserNotificationCenter.current().getNotificationSettings { settings in
                DispatchQueue.main.async { notificationPermission = settings.authorizationStatus }
            }
        }
    }

    private var header: some View {
        HStack {
            Button(action: onBack) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(IconButtonStyle())
            Text("Settings")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            Spacer()
        }
        .padding(12)
    }

    // MARK: - Sections

    private var providersSection: some View {
        section("Providers") {
            Toggle("Codex", isOn: binding(for: .codex))
            Toggle("Claude Code", isOn: binding(for: .claude))
            Toggle("Grok", isOn: binding(for: .grok))
            Toggle("Google Antigravity", isOn: binding(for: .antigravity))

            Divider().overlay(Theme.divider).padding(.vertical, 2)
            Text("How to connect")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.textTertiary)
            ProviderConnectList()
            Text("Credentials go only to their provider. Usage history stays on your Mac.")
                .font(.system(size: 10))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var displaySection: some View {
        section("Display") {
            let settings = state.settings
            if settings.trackedDisplayProviders.isEmpty {
                Text("Enable a provider to choose where its quota appears.")
                    .foregroundStyle(Theme.textSecondary)
            } else {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    GridRow {
                        Text("Provider")
                        Text("Dashboard").gridColumnAlignment(.center)
                        Text("Menu bar").gridColumnAlignment(.center)
                    }
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.textSecondary)
                    ForEach(settings.trackedDisplayProviders) { provider in
                        GridRow {
                            Text(provider.name).frame(maxWidth: .infinity, alignment: .leading)
                            visibilityToggle("Show \(provider.name) on the dashboard",
                                item: provider, hidden: $state.settings.hiddenDashboardProviders)
                            visibilityToggle("Show \(provider.name) in the menu bar",
                                item: provider, hidden: $state.settings.hiddenMenuBarProviders)
                        }
                    }
                }
                .padding(.vertical, 3)
            }

            if settings.dashboardProviders.contains(.antigravity) {
                Toggle("Show Claude and GPT in the Antigravity card",
                       isOn: $state.settings.showAntigravityPartnerModels)
                    .help("Controls the dashboard card, forecast tab and alerts. The menu bar still tracks the lowest active quota and status across all Antigravity groups.")
            }

            Divider().overlay(Theme.divider)
            menuBarPreview
            if settings.menuBarDisplayMode.showsText && settings.menuBarProviders.isEmpty {
                Text("Select a provider in the Menu bar column to show its quota.")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textSecondary)
            }
            DisclosureGroup {
                menuBarDisplayControls
            } label: {
                HStack {
                    Text("Menu bar options")
                    Spacer()
                    Text(settings.menuBarDisplayMode.label)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textSecondary)
                }
                .accessibilityElement(children: .combine)
            }

            DisclosureGroup("Dashboard sections") {
                ForEach(DashboardSection.allCases) { item in
                    visibilityToggle(item.label, item: item, hidden: $state.settings.hiddenDashboardSections, hideLabel: false)
                }
            }

            DisclosureGroup("Dashboard preview") {
                ScrollView {
                    DashboardContent()
                        .padding(7)
                        .disabled(true)
                        .allowsHitTesting(false)
                }
                .frame(height: 230)
                .background(Theme.divider.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
            }

            Toggle("Show quota remaining", isOn: $state.settings.showRemaining)
                .help("When off, quota bars and numbers show usage.")
        }
    }

    @ViewBuilder
    private func visibilityToggle<Item: Hashable>(_ label: String, item: Item, hidden: Binding<Set<Item>>,
                                                  hideLabel: Bool = true) -> some View {
        let toggle = Toggle(label, isOn: Binding(
            get: { !hidden.wrappedValue.contains(item) },
            set: { visible in
                if visible { hidden.wrappedValue.remove(item) }
                else { hidden.wrappedValue.insert(item) }
            }
        )).toggleStyle(.checkbox)
        if hideLabel { toggle.labelsHidden() }
        else { toggle }
    }

    private var forecastSection: some View {
        section("Forecast") {
            Picker("Default basis", selection: Binding(
                get: { state.settings.forecastBasis },
                set: { state.setBasis($0) }
            )) {
                ForEach(ForecastBasis.allCases) { Text($0.shortLabel).tag($0) }
            }
            .pickerStyle(.menu)
        }
    }

    private var menuBarPreview: some View {
        let mode = state.settings.menuBarDisplayMode
        let menuStatus = MenuBarTitleBuilder.status(state: state)
        let preview = MenuBarTitleBuilder.presentation(state: state)
        let readings = mode.showsProviderMarks ? MenuBarTitleBuilder.quotaReadings(state: state) : []
        let spoken = MenuBarMarks.accessibilityLabel(readings, showRemaining: state.settings.showRemaining)
        let label = Text("Menu bar preview")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Theme.textSecondary)
        let hasTitle = mode.showsProviderMarks ? !readings.isEmpty : !preview.title.isEmpty
        let chip = HStack(spacing: 4) {
            if MenuBarTitleBuilder.showsIdleSymbol(status: menuStatus, hasTitle: hasTitle) {
                Image(systemName: MenuBarTitleBuilder.symbol(for: menuStatus))
            }
            if mode.showsProviderMarks {
                if !readings.isEmpty {
                    MenuBarMarkTitle(readings: readings, stacked: mode == .stackedProviderMarks).colorScheme(.dark)
                }
            } else if !preview.title.isEmpty {
                Text(preview.title).font(.system(size: 12, weight: .medium).monospacedDigit())
            }
        }
        .foregroundStyle(Theme.textPrimary)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 6))

        return VStack(alignment: .leading, spacing: 4) {
            Group {
                if mode.showsProviderMarks {
                    VStack(alignment: .leading, spacing: 6) {
                        label
                        chip
                    }
                } else {
                    HStack(spacing: 6) {
                        label
                        Spacer()
                        chip
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(mode.showsProviderMarks
                ? (spoken.isEmpty ? "Menu bar preview, awaiting quota" : "Menu bar preview, \(spoken)")
                : (mode.showsText ? "Menu bar preview, \(preview.title)" : "Menu bar preview, icon only"))
            .accessibilityAddTraits(.isStaticText)

            if mode.showsProviderMarks, !readings.isEmpty {
                Text(readings.map { $0.provider.name }.joined(separator: " · "))
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !mode.showsProviderMarks, let key = preview.providerKey {
                Text(preview.title.hasPrefix("AI ") ? "AI = ReserveGauge · \(key)" : key)
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var menuBarDisplayControls: some View {
        let mode = state.settings.menuBarDisplayMode
        Picker("Menu bar mode", selection: $state.settings.menuBarDisplayMode) {
            ForEach(MenuBarDisplayMode.allCases) { Text($0.label).tag($0) }
        }
        .pickerStyle(.menu)

        Text(mode.detail)
            .font(.system(size: 10))
            .foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)

        if mode.showsProviderMarks || [.minimal, .compact, .auto].contains(mode) {
            Picker("Menu bar window", selection: $state.settings.menuBarWindow) {
                Text("5-hour").tag(WindowKind.fiveHour)
                Text("Weekly").tag(WindowKind.sevenDay)
            }
            .pickerStyle(.menu)
        }

        if mode == .providerFocus, !state.settings.menuBarProviders.isEmpty {
            Picker("Show provider", selection: Binding(
                get: { state.settings.selectedMenuBarProvider },
                set: { state.settings.menuBarFocusedProvider = $0 }
            )) {
                ForEach(state.settings.menuBarProviders) { Text($0.name).tag(Optional($0)) }
            }
            .pickerStyle(.menu)
        }

        if mode.showsText && state.settings.menuBarProviders.contains(.antigravity) {
            Text("For each window, Antigravity uses the lowest quota remaining across model groups.")
                .font(.system(size: 10))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var generalSection: some View {
        section("General") {
            Toggle("Show spend in £ (GBP)", isOn: $state.settings.currencyGBP)
            Text("Estimated spend uses approximate token prices; off shows $ (USD).")
                .font(.system(size: 9.5)).foregroundStyle(Theme.textTertiary)
            Toggle("Show spend tracking", isOn: $state.settings.showSpendTracking)
            Text("Today, 30-day and weekly spend estimates in Daily usage. Off hides all of them.")
                .font(.system(size: 9.5)).foregroundStyle(Theme.textTertiary)
            Stepper(value: $state.settings.extraUsageBudgetGBP, in: 0...1000, step: 5) {
                Text(state.settings.extraUsageBudgetGBP > 0
                     ? "Overage budget: £\(Int(state.settings.extraUsageBudgetGBP))"
                     : "Overage budget: off")
                    .font(.system(size: 12))
            }
            Text("Warns when Claude pre-paid overage (real money beyond your plan) crosses this.")
                .font(.system(size: 9.5)).foregroundStyle(Theme.textTertiary)
            Toggle("Start at login", isOn: Binding(
                get: { state.startAtLoginEffective },
                set: { state.setStartAtLogin($0) }
            ))
        }
    }


    private var notificationsSection: some View {
        section("Notifications") {
            Toggle("Enable alerts", isOn: Binding(
                get: { state.settings.notificationsEnabled },
                set: { state.setNotifications($0) }
            ))
            if state.settings.notificationsEnabled {
                Toggle("Notify when a limit resets", isOn: Binding(
                    get: { state.settings.notifyOnReset },
                    set: { state.setNotifyOnReset($0) }
                ))
                Text("Reset alerts include expected reminders for remembered signed-out accounts. Sign in to confirm current availability.")
                    .font(.system(size: 9.5)).foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                if notificationPermission == .denied {
                    Text("macOS has blocked ReserveGauge alerts. Allow notifications in System Settings, then return here.")
                        .font(.system(size: 9.5)).foregroundStyle(Theme.watch)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Toggle("Usage & pace warnings", isOn: $state.settings.notifyUsageWarnings)
                if state.settings.notifyUsageWarnings {
                    thresholdRow("5h usage above", value: $state.settings.notificationThresholds.fiveHourUsageAbove, range: 50...100)
                    thresholdRow("5h forecast above", value: $state.settings.notificationThresholds.fiveHourForecastAbove, range: 50...140)
                    thresholdRow("Time to limit under (min)", value: $state.settings.notificationThresholds.timeToLimitUnderMinutes, range: 10...120)
                }
                snoozeRow
                Text("Alerts are silenced in demo mode.")
                    .font(.system(size: 9.5)).foregroundStyle(Theme.textTertiary)
            }
        }
    }

    /// "Done for the day" snooze: mute alerts for a while without disabling them.
    @ViewBuilder
    private var snoozeRow: some View {
        HStack {
            if let until = state.settings.notificationsSnoozedUntil, until > Date() {
                Text("Snoozed until \(TimeFormatting.clock(until))")
                    .font(.system(size: 11)).foregroundStyle(Theme.watch)
                Spacer()
                smallButton("Resume") { state.settings.notificationsSnoozedUntil = nil }
            } else {
                Text("Snooze alerts").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                Spacer()
                Menu("Snooze") {
                    Button("For 1 hour") { snooze(3600) }
                    Button("For 3 hours") { snooze(3 * 3600) }
                    Button("Until tomorrow") { snoozeUntilTomorrow() }
                }
                .menuStyle(.borderlessButton).fixedSize()
            }
        }
    }

    private func snooze(_ seconds: TimeInterval) {
        state.settings.notificationsSnoozedUntil = Date().addingTimeInterval(seconds)
    }
    private func snoozeUntilTomorrow() {
        let cal = Calendar.current
        let tomorrow = cal.date(byAdding: .day, value: 1, to: Date()) ?? Date()
        state.settings.notificationsSnoozedUntil =
            cal.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow)
    }

    private var activitySection: some View {
        section("Activity") {
            Toggle("Show activity in the menu bar", isOn: Binding(
                get: { state.settings.activityOrbEnabled },
                set: { state.setActivityOrbEnabled($0) }
            ))
            if let error = state.activityHookError {
                Text(error).font(.caption).foregroundStyle(Theme.textTertiary)
            }
            Text("Colour rises through the Claude Code and Codex logos while they work. Turn on alerts for a notification when work finishes.")
                .font(.system(size: 9.5)).foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            if state.settings.activityOrbEnabled {
                Text("Turning this on adds lightweight hooks to Claude Code and Codex so the app can tell when they start and finish. Turning it off removes them again.")
                    .font(.system(size: 9.5)).foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Uses a little more battery while agents are running, since it checks for activity more often. Smart polling eases off automatically on battery and speeds up when you're plugged in.")
                    .font(.system(size: 9.5)).foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)

                if !state.activitySubagentHooksInstalled {
                    smallButton("Update activity hooks") { state.setActivityOrbEnabled(true) }
                }
                Text("To enable Codex subagent counts, review the ReserveGauge hooks with /hooks in Codex.")
                    .font(.system(size: 9.5)).foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)

                Toggle("Show running agents in the app", isOn: Binding(
                    get: { state.settings.showAgentsInApp },
                    set: { state.settings.showAgentsInApp = $0 }
                ))
            }
        }
    }

    private var claudeSection: some View {
        section("Claude bridge") {
            HStack(spacing: 6) {
                StatusPill(text: bridgeStateLabel, color: bridgeStateColor)
                Spacer()
            }
            HStack(spacing: 8) {
                smallButton("Install") { bridgeMessage = state.installClaudeBridge() }
                smallButton("Repair") { bridgeMessage = state.repairClaudeBridge() }
                smallButton("Uninstall") { bridgeMessage = state.uninstallClaudeBridge() }
            }
            if let bridgeMessage {
                Text(bridgeMessage).font(.system(size: 10)).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var codexSection: some View {
        section("Codex") {
            HStack {
                StatusPill(text: state.codexAvailable ? "Found in PATH" : "Not found",
                           color: state.codexAvailable ? Theme.safe : Theme.neutral)
                Spacer()
            }
            Text(state.codexAvailable
                 ? "Codex usage appears live when demo mode is off."
                 : "Install the Codex CLI to enable live usage.")
                .font(.system(size: 10)).foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var comingSoonSection: some View {
        section("More providers") {
            ForEach(["Cursor"], id: \.self) { name in
                HStack {
                    Image(systemName: "plus.circle")
                        .font(.system(size: 11)).foregroundStyle(Theme.textTertiary)
                    Text(name).foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Text("coming soon").font(.system(size: 10)).foregroundStyle(Theme.textTertiary)
                }
            }
        }
    }

    private var dataSection: some View {
        section("Data") {
            Toggle("Demo mode", isOn: Binding(
                get: { state.settings.demoMode },
                set: { state.setDemoMode($0) }
            ))
            Text("Shows sample data so you can explore the app without your own usage.")
                .font(.system(size: 9.5)).foregroundStyle(Theme.textTertiary)
            if !state.settings.demoMode {
                HStack {
                    smallButton("Export CSV", action: exportHistory)
                    Spacer()
                }
                if historyExportFailed {
                    Text("Couldn’t export a CSV. Check that the local data folder is writable and try again.")
                        .font(.caption).foregroundStyle(.red)
                }
                DisclosureGroup {
                    HStack {
                        smallButton("Reset history") { confirmingHistoryReset = true }
                        Spacer()
                    }
                    if historyResetFailed {
                        Text("Couldn’t clear history. Check that the local data folder is writable and try again.")
                            .font(.caption).foregroundStyle(.red)
                    }
                    Text("Readings older than \(state.settings.retentionDays) days are automatically removed.")
                        .font(.system(size: 9.5)).foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                } label: {
                    Text("Advanced").font(.system(size: 12))
                }
            }
        }
    }

    private func exportHistory() {
        historyExportFailed = state.exportCSV() == nil
    }

    private var feedbackSection: some View {
        section("Feedback") {
            HStack {
                smallButton("Report a bug or suggestion") { sendFeedback() }
                Spacer()
            }
            Text("Opens your email app.")
                .font(.system(size: 9.5)).foregroundStyle(Theme.textTertiary)
        }
    }

    /// Open the mail client with version + OS prefilled so reports have context.
    private func sendFeedback() {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let subject = "ReserveGauge feedback (v\(v))"
        let body = "What happened, or what you'd like next:\n\n\n---\nApp v\(v) · \(os)"
        func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s }
        if let url = URL(string: "mailto:hello@reservegauge.com?subject=\(enc(subject))&body=\(enc(body))") {
            NSWorkspace.shared.open(url)
        }
    }

    private var diagnosticsSection: some View {
        section("Diagnostics") {
            ForEach(state.sortedEnabledProviders, id: \.self) { p in
                if let h = state.providerHealth[p] {
                    HStack {
                        Text(p.displayName).foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Text("\(h.state.rawValue) · \(h.detail)")
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.textTertiary)
                    }
                }
            }
            if let last = state.lastRefresh {
                Text("Last update: \(TimeFormatting.clock(last))")
                    .font(.system(size: 9.5)).foregroundStyle(Theme.textTertiary)
            }
            HStack {
                smallButton("Copy redacted diagnostics") { state.copyDiagnostics() }
                Spacer()
            }
        }
    }

    // MARK: - Helpers

    private func binding(for provider: Provider) -> Binding<Bool> {
        Binding(
            get: { state.settings.enabledProviders.contains(provider) },
            set: { state.toggleProvider(provider, enabled: $0) }
        )
    }

    private func thresholdRow(_ label: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack {
            Text(label).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
            Spacer()
            Text("\(Int(value.wrappedValue))").font(.monoNumber(11)).foregroundStyle(Theme.textPrimary)
            Stepper("", value: value, in: range, step: 5).labelsHidden()
        }
    }

    private var bridgeStateLabel: String {
        switch state.claudeBridgeState.state {
        case .installed: return "Installed"
        case .wrapping: return "Wrapping existing"
        case .foreign: return "Other status line"
        case .notInstalled: return "Not installed"
        case .error: return "Error"
        }
    }

    private var bridgeStateColor: Color {
        switch state.claudeBridgeState.state {
        case .installed, .wrapping: return Theme.safe
        case .foreign: return Theme.watch
        case .notInstalled: return Theme.neutral
        case .error: return Theme.limited
        }
    }

    private func smallButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 10).padding(.vertical, 5)
        }
        .buttonStyle(.plain)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(Theme.stroke, lineWidth: 1))
        .foregroundStyle(Theme.textPrimary)
    }

    @ViewBuilder
    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.textTertiary)
                .tracking(0.5)
            content()
                .font(.system(size: 12))
                .foregroundStyle(Theme.textPrimary)
                .tint(Theme.accent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background {
            // Settings is dense — use a properly frosted, slightly tinted backing
            // (not near-clear glass) so every label reads over any backdrop.
            let s = RoundedRectangle(cornerRadius: Theme.cardCorner, style: .continuous)
            s.fill(.regularMaterial)
                .overlay(s.fill(Color.black.opacity(0.18)))
        }
        .overlay(RoundedRectangle(cornerRadius: Theme.cardCorner, style: .continuous)
            .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75))
    }
}
