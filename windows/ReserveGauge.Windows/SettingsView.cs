using System.Windows;
using System.Windows.Controls;
using Orientation = System.Windows.Controls.Orientation;

namespace ReserveGauge.Windows;

/// <summary>The settings page, grouped and worded like the Mac's. Only settings Windows backs appear.</summary>
internal static class SettingsView
{
    /// <param name="changed">Called after any change; true when a provider has just been switched on.</param>
    internal static void Build(StackPanel into, IReadOnlyList<Snapshot> snapshots, DashboardWindow owner, Action<bool> changed)
    {
        var settings = AppSettings.Current;
        // Connection is about this PC's own readings, which demo mode leaves alone.
        var stored = owner.ReadStoredSnapshots();

        var providers = Section("PROVIDERS");
        foreach (var provider in ProviderInfo.All)
        {
            var choice = settings.For(provider.Key);
            providers.Children.Add(Theme.Check(provider.Name, provider.Name, choice.Enabled, on => { choice.Enabled = on; changed(on); }));
        }
        providers.Children.Add(Rule());
        providers.Children.Add(Gap(Theme.Label("How to connect", 11, Theme.Tertiary, bold: true), 0, 6));
        foreach (var provider in ProviderInfo.All)
        {
            var connected = stored.Any(s => s.Provider == provider.Key && DateTimeOffset.UtcNow - s.Timestamp < TimeSpan.FromHours(1));
            var row = new DockPanel { Margin = new Thickness(0, 0, 0, 7) };
            var mark = Theme.Label(connected ? "●" : "○", 11, connected ? Theme.Safe : Theme.Tertiary);
            mark.Width = 20; mark.VerticalAlignment = VerticalAlignment.Top; mark.Margin = new Thickness(2, 1, 0, 0);
            row.Children.Add(mark);
            var words = new StackPanel();
            words.Children.Add(Theme.Label(connected ? $"{provider.Name} · connected" : provider.Name, 12, Theme.Secondary, bold: true));
            words.Children.Add(Theme.Label(provider.HowToConnect, 11, Theme.Secondary));
            row.Children.Add(words);
            providers.Children.Add(row);
        }
        providers.Children.Add(Theme.Label("Credentials go only to their provider. Usage history stays on this PC.", 11, Theme.Tertiary));
        into.Children.Add(Theme.CardOf(providers));

        var display = Section("DISPLAY");
        display.Children.Add(Columns(Theme.Label("Provider", 11.5, Theme.Secondary, bold: true), Centred(Theme.Label("Dashboard", 11.5, Theme.Secondary, bold: true)), Centred(Theme.Label("Taskbar", 11.5, Theme.Secondary, bold: true))));
        var enabled = ProviderInfo.All.Where(p => settings.For(p.Key).Enabled).ToList();
        foreach (var provider in enabled)
        {
            var choice = settings.For(provider.Key);
            display.Children.Add(Columns(
                Theme.Label(provider.Name, 13, Theme.Text),
                Centred(Theme.Check("", $"Show {provider.Name} on the dashboard", choice.OnDashboard, on => { choice.OnDashboard = on; changed(false); })),
                Centred(Theme.Check("", $"Show {provider.Name} on the taskbar", choice.OnStrip, on => { choice.OnStrip = on; changed(false); }))));
        }
        if (enabled.Count == 0) { display.Children.Add(Theme.Label("Switch a provider on above.", 11, Theme.Tertiary)); }
        if (settings.For("gemini").Enabled)
        {
            display.Children.Add(Theme.Check("Show Claude and GPT in the Antigravity card", "Show Claude and GPT in the Antigravity card", settings.ShowAntigravityPartnerModels,
                on => { settings.ShowAntigravityPartnerModels = on; changed(false); }));
            display.Children.Add(Note("Controls the dashboard card, forecasts and alerts. The taskbar still uses the lowest active quota."));
        }
        display.Children.Add(Rule());
        display.Children.Add(Gap(Theme.Label("Taskbar preview", 12, Theme.Secondary), 0, 6));
        display.Children.Add(new Border { Background = Theme.Track, CornerRadius = new CornerRadius(8), Height = 44, HorizontalAlignment = System.Windows.HorizontalAlignment.Left, Padding = new Thickness(4, 0, 4, 0), Child = StripWindow.Cells(snapshots, size: settings.StripSize) });
        Choices(display, "Size", "size", settings.StripSize, size => { settings.StripSize = size; changed(false); });
        display.Children.Add(Gap(Theme.Label("Auto uses the fullest size that fits without covering an app. Hover small sizes for the details.", 11, Theme.Tertiary), 5, 0));
        Choices(display, "Spacing", "spacing", settings.StripSpacing, spacing => { settings.StripSpacing = spacing; changed(false); });
        Choices(display, "Position", "position", settings.StripPosition, position => { settings.StripPosition = position; changed(false); }, StripPosition.Custom);
        display.Children.Add(Gap(Theme.Label(settings.StripPosition == StripPosition.Custom ? "Placed by dragging. Pick another position to reset." : "Or drag the readings along the taskbar.", 11, Theme.Tertiary), 5, 0));
        display.Children.Add(Gap(Theme.Label("Taskbar window", 12, Theme.Secondary), 12, 6));
        var windows = new StackPanel { Orientation = Orientation.Horizontal };
        windows.Children.Add(Theme.Segment("Weekly", "window", settings.StripShowsLongWindow, () => { settings.StripShowsLongWindow = true; changed(false); }));
        windows.Children.Add(Theme.Segment("Session (5h)", "window", !settings.StripShowsLongWindow, () => { settings.StripShowsLongWindow = false; changed(false); }));
        display.Children.Add(windows);
        display.Children.Add(Gap(Theme.Label("Providers without the chosen window show the one they have.", 11, Theme.Tertiary), 5,
            settings.For("gemini") is { Enabled: true, OnStrip: true } ? 0 : 10));
        if (settings.For("gemini") is { Enabled: true, OnStrip: true })
        {
            display.Children.Add(Gap(Theme.Label("For each window, Antigravity uses the lowest quota remaining across model groups.", 11, Theme.Tertiary), 3, 10));
        }
        display.Children.Add(Theme.Check("Show quota remaining", "Show quota remaining", settings.ShowRemaining, on => { settings.ShowRemaining = on; changed(false); }));
        display.Children.Add(Theme.Check("Show activity on the taskbar", "Show activity on the taskbar", settings.TaskbarActivity, on => { settings.TaskbarActivity = on; changed(false); }));
        display.Children.Add(Note("Colour rises through the provider marks on the taskbar while their agents work. Off keeps the marks still."));
        display.Children.Add(Gap(Theme.Label("Dashboard sections", 12, Theme.Secondary, bold: true), 14, 4));
        foreach (var (key, label) in AppSettings.Sections)
        {
            display.Children.Add(Theme.Check(label, $"Show {label} on the dashboard", settings.Shows(key), on =>
            {
                settings.HiddenSections.Remove(key);
                if (!on) { settings.HiddenSections.Add(key); }
                changed(false);
            }));
        }
        into.Children.Add(Theme.CardOf(display));

        var general = Section("GENERAL");
        general.Children.Add(Theme.Check("Show spend in £ (GBP)", "Show spend in pounds", settings.SpendInGbp, on => { settings.SpendInGbp = on; changed(false); }));
        general.Children.Add(Note("Estimated spend uses approximate token prices; off shows $ (USD)."));
        general.Children.Add(Theme.Check("Show spend tracking", "Show spend tracking", settings.ShowSpendTracking, on => { settings.ShowSpendTracking = on; changed(false); }));
        general.Children.Add(Note("Today, 30-day and weekly spend estimates in Daily usage. Off hides all of them."));
        general.Children.Add(Theme.Check("Start with Windows", "Start with Windows", Startup.IsEnabled, on =>
        {
            try { Startup.Set(on); }
            catch (Exception exception) when (exception is UnauthorizedAccessException or System.Security.SecurityException or System.IO.IOException) { }
            changed(false); // Re-reads the registry, so the box shows what really happened.
        }));
        general.Children.Add(Theme.Check("Claude Code activity hooks", "Claude Code activity hooks", ClaudeHooks.IsInstalled(), on =>
        {
            hookProblem = on ? ClaudeHooks.Install() : ClaudeHooks.Uninstall();
            // The app watches the hooks' folder from the start, before the first hook writes to it.
            if (on && hookProblem is null) { try { System.IO.Directory.CreateDirectory(ClaudeHooks.RecordsFolder); } catch (System.IO.IOException) { } }
            AgentActivity.Rescan();
            changed(false); // Re-reads Claude Code's settings, so the box shows what really happened.
        }));
        general.Children.Add(Gap(Theme.Label(hookProblem
            ?? "Shows active Claude Code turns and subagents during long, quiet steps.",
            11, hookProblem is null ? Theme.Tertiary : Theme.Watch), 5, 10));
        if (ClaudeHooks.IsInstalled() && !ClaudeHooks.SubagentsInstalled())
        {
            general.Children.Add(Theme.TextButton("Update Claude Code activity hooks", () =>
            {
                hookProblem = ClaudeHooks.Install();
                AgentActivity.Rescan();
                changed(false);
            }));
        }
        general.Children.Add(Theme.Check("Codex subagent hooks", "Codex subagent hooks", ClaudeHooks.CodexInstalled(), on =>
        {
            codexHookProblem = ClaudeHooks.SetCodex(on);
            AgentActivity.Rescan();
            changed(false);
        }));
        general.Children.Add(Gap(Theme.Label(codexHookProblem
            ?? "After enabling, review the ReserveGauge hooks with /hooks in Codex.",
            11, codexHookProblem is null ? Theme.Tertiary : Theme.Watch), 5, 10));
        general.Children.Add(Rule());
        general.Children.Add(UpdateRow(owner));
        into.Children.Add(Theme.CardOf(general));

        into.Children.Add(Theme.CardOf(AlertsSection(settings, changed)));
        into.Children.Add(Theme.CardOf(DataSection(settings, owner, changed)));
        into.Children.Add(Theme.CardOf(FeedbackSection(owner)));
    }

    /// <summary>The Mac's Notifications section. Thresholds are the Mac's defaults, fixed here.</summary>
    private static StackPanel AlertsSection(AppSettings settings, Action<bool> changed)
    {
        var alerts = Section("ALERTS");
        alerts.Children.Add(Theme.Check("Enable alerts", "Enable alerts", settings.AlertsEnabled, on => { settings.AlertsEnabled = on; changed(false); }));
        if (!settings.AlertsEnabled)
        {
            alerts.Children.Add(Note("Windows notifications for usage warnings and resets."));
            return alerts;
        }
        alerts.Children.Add(Note("Alerts arrive as Windows notifications from the tray icon. If none appear, check Notifications in Windows Settings."));
        alerts.Children.Add(Theme.Check("Notify when a limit resets", "Notify when a limit resets", settings.AlertOnReset, on => { settings.AlertOnReset = on; changed(false); }));
        alerts.Children.Add(Note("Reminds you when a quota window's expected reset is due. Open ReserveGauge to confirm the new figures."));
        alerts.Children.Add(Theme.Check("Usage & pace warnings", "Usage and pace warnings", settings.AlertUsageWarnings, on => { settings.AlertUsageWarnings = on; changed(false); }));
        alerts.Children.Add(Note($"When 5h usage passes {Alerts.SessionUsageAbove:0}% or its forecast passes {Alerts.SessionForecastAbove:0}%, the limit is under an hour away, or a weekly or monthly quota is projected to run out or runs {Alerts.LongPaceAbovePoints:0} points ahead of an even pace. Each warning comes once per window."));
        var row = new DockPanel { Margin = new Thickness(0, 6, 0, 0) };
        var buttons = new StackPanel { Orientation = Orientation.Horizontal };
        DockPanel.SetDock(buttons, Dock.Right);
        row.Children.Add(buttons);
        if (settings.AlertsSnoozed(DateTimeOffset.UtcNow) && settings.AlertsSnoozedUntil is { } until)
        {
            buttons.Children.Add(Theme.TextButton("Resume", () => { settings.AlertsSnoozedUntil = null; changed(false); }));
            row.Children.Add(Theme.Label($"Snoozed until {DashboardWindow.Clock(until)}", 11.5, Theme.Watch));
        }
        else
        {
            void Snooze(DateTimeOffset end) { settings.AlertsSnoozedUntil = end; changed(false); }
            buttons.Children.Add(Theme.TextButton("For 1 hour", () => Snooze(DateTimeOffset.Now.AddHours(1))));
            buttons.Children.Add(Theme.TextButton("For 3 hours", () => Snooze(DateTimeOffset.Now.AddHours(3))));
            // The Mac's "Until tomorrow": 09:00 the next day.
            buttons.Children.Add(Theme.TextButton("Until tomorrow", () => Snooze(new DateTimeOffset(DateTime.Today.AddDays(1).AddHours(9)))));
            row.Children.Add(Theme.Label("Snooze alerts", 11.5, Theme.Secondary));
        }
        alerts.Children.Add(row);
        alerts.Children.Add(Gap(Note("Alerts are silenced in demo mode."), 8, 0));
        return alerts;
    }

    /// <summary>The Mac's Data section: demo mode, and the history tools demo mode never offers.</summary>
    private static StackPanel DataSection(AppSettings settings, DashboardWindow owner, Action<bool> changed)
    {
        var data = Section("DATA");
        // Turning demo off fetches fresh readings straight away.
        data.Children.Add(Theme.Check("Demo mode", "Demo mode", settings.DemoMode, on => { settings.DemoMode = on; confirmingReset = false; changed(!on); }));
        data.Children.Add(Note("Shows sample data so you can explore the app without your own usage."));
        if (settings.DemoMode)
        {
            data.Children.Add(Note("Export and reset are off in demo mode, so your own history is never touched."));
            return data;
        }
        data.Children.Add(Rule());
        var tools = new WrapPanel();
        tools.Children.Add(Theme.TextButton("Export CSV", () => { Export(owner); changed(false); }));
        tools.Children.Add(Theme.TextButton("Reset history", () => { confirmingReset = true; resetFailed = false; changed(false); }));
        ((FrameworkElement)tools.Children[0]).Margin = new Thickness(0);
        data.Children.Add(tools);
        if (exportFailed) { data.Children.Add(Gap(Theme.Label("Couldn't export a CSV. Check that the folder you chose is writable and try again.", 11, Theme.Risky), 6, 0)); }
        if (confirmingReset)
        {
            var confirm = new StackPanel { Margin = new Thickness(0, 10, 0, 0) };
            confirm.Children.Add(Theme.Label("Reset history?", 12, Theme.Text, bold: true));
            confirm.Children.Add(Gap(Theme.Label("This clears saved quota readings and forecast history on this PC. Your provider session history stays in place.", 11, Theme.Secondary), 3, 8));
            var choices = new WrapPanel();
            choices.Children.Add(Theme.TextButton("Export CSV", () => { Export(owner); changed(false); }));
            choices.Children.Add(Theme.TextButton("Reset history", () => { resetFailed = !owner.ResetHistory(); confirmingReset = false; changed(false); }));
            choices.Children.Add(Theme.TextButton("Cancel", () => { confirmingReset = false; changed(false); }));
            ((FrameworkElement)choices.Children[0]).Margin = new Thickness(0);
            confirm.Children.Add(choices);
            data.Children.Add(confirm);
        }
        if (resetFailed) { data.Children.Add(Gap(Theme.Label("Couldn't clear history. Check that the local data folder is writable and try again.", 11, Theme.Risky), 6, 0)); }
        data.Children.Add(Gap(Note("Readings older than 14 days are removed automatically as the history grows."), 8, 0));
        return data;
    }

    private static void Export(DashboardWindow owner)
    {
        var dialog = new Microsoft.Win32.SaveFileDialog { FileName = "reservegauge-export.csv", DefaultExt = ".csv", Filter = "CSV file (*.csv)|*.csv" };
        if (dialog.ShowDialog(owner) != true) { return; }
        exportFailed = !owner.ExportHistory(dialog.FileName);
        // As the Mac reveals the export in Finder.
        if (!exportFailed) { System.Diagnostics.Process.Start("explorer.exe", $"/select,\"{dialog.FileName}\"")?.Dispose(); }
    }

    private static StackPanel FeedbackSection(DashboardWindow owner)
    {
        var feedback = Section("FEEDBACK");
        var buttons = new WrapPanel();
        buttons.Children.Add(Theme.TextButton("Report a bug or suggestion", () =>
            System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(HistoryTools.IssuesPage) { UseShellExecute = true })?.Dispose()));
        var copied = Theme.Label("", 11, Theme.Tertiary);
        buttons.Children.Add(Theme.TextButton("Copy redacted diagnostics", () =>
        {
            try { System.Windows.Clipboard.SetText(owner.Diagnostics()); copied.Text = "Copied. Tokens, emails, account ids and your user name are left out."; }
            catch (System.Runtime.InteropServices.COMException) { copied.Text = "The clipboard is busy. Try again."; }
        }));
        ((FrameworkElement)buttons.Children[0]).Margin = new Thickness(0);
        feedback.Children.Add(buttons);
        feedback.Children.Add(Gap(Note("Reports open a new GitHub issue in your browser. Paste the diagnostics there if they help."), 6, 0));
        feedback.Children.Add(copied);
        return feedback;
    }

    private static TextBlock Note(string text) => Gap(Theme.Label(text, 11, Theme.Tertiary), 3, 8);

    // Kept across rebuilds, which happen on every refresh while Settings is open.
    private static string? hookProblem, codexHookProblem;
    private static bool confirmingReset, resetFailed, exportFailed;

    private static DockPanel UpdateRow(DashboardWindow owner)
    {
        var row = new DockPanel { LastChildFill = true };
        var words = Theme.Label("", 11.5, Theme.Secondary);
        words.TextWrapping = TextWrapping.Wrap;
        var check = Theme.TextButton("Check for updates", () => _ = Updates.CheckNowAsync());
        var install = Theme.TextButton("Update", () =>
        {
            if (Updates.CanInstall && Updates.InstallProblem is null) { _ = owner.UpdateNowAsync(); } else { Updates.OpenPage(); }
        });
        DockPanel.SetDock(check, Dock.Right);
        DockPanel.SetDock(install, Dock.Right);
        row.Children.Add(check);
        row.Children.Add(install);
        row.Children.Add(words);
        void Show()
        {
            words.Text = Updates.Installing ? "Downloading and installing..." : Updates.Checking ? "Checking..."
                : Updates.InstallProblem ?? Updates.Last?.Message ?? $"Version {Updates.Current}";
            check.IsEnabled = !Updates.Checking && !Updates.Installing;
            install.Content = Updates.CanInstall && Updates.InstallProblem is null ? "Update" : "Download";
            install.IsEnabled = !Updates.Installing;
            install.Visibility = !Updates.Checking && Updates.Last?.Page is not null ? Visibility.Visible : Visibility.Collapsed;
        }
        Updates.Changed += Show;
        row.Unloaded += (_, _) => Updates.Changed -= Show;
        Show();
        return row;
    }

    private static void Choices<T>(StackPanel into, string title, string group, T selected, Action<T> chosen, params T[] hidden) where T : struct, Enum
    {
        into.Children.Add(Gap(Theme.Label(title, 12, Theme.Secondary), 12, 6));
        var row = new WrapPanel();
        foreach (var value in Enum.GetValues<T>().Except(hidden))
        {
            row.Children.Add(Theme.Segment(value.ToString(), group, value.Equals(selected), () => chosen(value)));
        }
        into.Children.Add(row);
    }

    private static StackPanel Section(string title)
    {
        var panel = new StackPanel();
        panel.Children.Add(Gap(Theme.Label(title, 11, Theme.Tertiary, bold: true), 0, 6));
        return panel;
    }

    private static Border Rule() => new() { Height = 1, Background = Theme.Divider, Margin = new Thickness(0, 9, 0, 9) };

    private static T Gap<T>(T element, double top, double bottom) where T : FrameworkElement { element.Margin = new Thickness(0, top, 0, bottom); return element; }

    private static T Centred<T>(T element) where T : FrameworkElement { element.HorizontalAlignment = System.Windows.HorizontalAlignment.Center; return element; }

    private static Grid Columns(UIElement first, UIElement second, UIElement third)
    {
        var grid = new Grid { MinHeight = 27 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(82) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(70) });
        grid.Children.Add(first);
        Grid.SetColumn(second, 1); grid.Children.Add(second);
        Grid.SetColumn(third, 2); grid.Children.Add(third);
        return grid;
    }
}
