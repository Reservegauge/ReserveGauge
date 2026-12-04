using System.Windows;
using System.Windows.Controls;
using Orientation = System.Windows.Controls.Orientation;

namespace ReserveGauge.Windows;

/// <summary>The settings page, grouped and worded like the Mac's. Only settings Windows backs appear.</summary>
internal static class SettingsView
{
    /// <param name="changed">Called after any change; true when a provider has just been switched on.</param>
    internal static void Build(StackPanel into, IReadOnlyList<Snapshot> snapshots, Action<bool> changed)
    {
        var settings = AppSettings.Current;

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
            var connected = snapshots.Any(s => s.Provider == provider.Key && DateTimeOffset.UtcNow - s.Timestamp < TimeSpan.FromHours(1));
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
        display.Children.Add(Gap(Theme.Label("Providers without the chosen window show the one they have.", 11, Theme.Tertiary), 5, 10));
        display.Children.Add(Theme.Check("Show quota remaining", "Show quota remaining", settings.ShowRemaining, on => { settings.ShowRemaining = on; changed(false); }));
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
            ?? "Keeps a Claude Code turn showing as working through long, quiet steps, and stops it when the turn ends. Adds small hooks to Claude Code's settings; turning this off removes them.",
            11, hookProblem is null ? Theme.Tertiary : Theme.Watch), 5, 10));
        general.Children.Add(Rule());
        general.Children.Add(UpdateRow());
        into.Children.Add(Theme.CardOf(general));
    }

    // Kept across rebuilds, which happen on every refresh while Settings is open.
    private static string? hookProblem;
    private static Updates.Result? updateResult;
    private static bool checkingForUpdate;
    private static Action? showUpdate;

    private static DockPanel UpdateRow()
    {
        var row = new DockPanel { LastChildFill = true };
        var words = Theme.Label("", 11.5, Theme.Secondary);
        var check = Theme.TextButton("Check for updates", async () =>
        {
            if (checkingForUpdate) { return; }
            checkingForUpdate = true;
            showUpdate?.Invoke();
            updateResult = await Updates.CheckAsync();
            checkingForUpdate = false;
            showUpdate?.Invoke();
        });
        var open = Theme.TextButton("Download", () =>
        {
            if (updateResult?.Page is { } page) { System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(page) { UseShellExecute = true })?.Dispose(); }
        });
        DockPanel.SetDock(check, Dock.Right);
        DockPanel.SetDock(open, Dock.Right);
        row.Children.Add(check);
        row.Children.Add(open);
        row.Children.Add(words);
        showUpdate = () =>
        {
            words.Text = checkingForUpdate ? "Checking..." : updateResult?.Message ?? $"Version {Updates.Current}";
            check.IsEnabled = !checkingForUpdate;
            open.Visibility = !checkingForUpdate && updateResult?.Page is not null ? Visibility.Visible : Visibility.Collapsed;
        };
        showUpdate();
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
