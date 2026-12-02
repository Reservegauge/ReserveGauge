using System.IO;
using System.Windows;
using System.Windows.Controls;
using Media = System.Windows.Media;
using Orientation = System.Windows.Controls.Orientation;
using HAlign = System.Windows.HorizontalAlignment;

namespace ReserveGauge.Windows;

/// <summary>The dashboard and its settings page, laid out like the Mac popover.</summary>
public sealed class DashboardWindow : Window
{
    private readonly ContentControl header = new();
    private readonly StackPanel body = new() { Margin = new Thickness(14, 14, 14, 2) };
    private readonly ScrollViewer scroll;
    private readonly TextBlock status = Theme.Label("Waiting for first reading", 11, Theme.Tertiary);
    private readonly string snapshotsPath = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "ReserveGauge", "snapshots.ndjson");
    private readonly Dictionary<string, string> notes = new();
    private readonly Dictionary<string, DateTimeOffset> lastRead = new();
    private bool showingSettings, refreshing;

    public event EventHandler<string>? TrayTextChanged;
    public event EventHandler? RequestExit;

    public DashboardWindow()
    {
        // Closing only hides the dashboard, so the strip stays put. Quit and the tray menu exit.
        Closing += (_, e) => { e.Cancel = true; Hide(); };
        Resources.MergedDictionaries.Add(Theme.Resources);
        Title = "ReserveGauge";
        Width = 420; Height = Math.Min(720, SystemParameters.WorkArea.Height - 24);
        // On top while open, like a popover: it can never be open but buried, so one click always closes it.
        ShowInTaskbar = false; Topmost = true; WindowStyle = WindowStyle.None; ResizeMode = ResizeMode.NoResize;
        Background = Media.Brushes.Transparent; Foreground = Theme.Text;
        Taskbar.KeepOutOfAltTab(this);
        FontFamily = new Media.FontFamily("Segoe UI Variable Text, Segoe UI"); UseLayoutRounding = true;
        Loaded += (_, _) => { Left = SystemParameters.WorkArea.Right - ActualWidth - 12; Top = SystemParameters.WorkArea.Bottom - ActualHeight - 12; };
        KeyDown += (_, e) =>
        {
            if (e.Key != System.Windows.Input.Key.Escape) { return; }
            if (showingSettings) { ShowSettings(false); } else { Hide(); }
        };

        var root = new Grid();
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.Children.Add(new Border { BorderBrush = Theme.Divider, BorderThickness = new Thickness(0, 0, 0, 1), Padding = new Thickness(16, 13, 14, 13), Child = header });
        scroll = new ScrollViewer { VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Content = body };
        Grid.SetRow(scroll, 1); root.Children.Add(scroll);
        var footer = BuildFooter(); Grid.SetRow(footer, 2); root.Children.Add(footer);
        var surface = new Border { Child = root };
        Content = surface;
        Glass.Attach(this, blurred =>
        {
            // Blurred: a light tint, and Windows draws the rounded edge. Solid: the app draws both.
            surface.Background = blurred ? Theme.Tint : Theme.Window;
            surface.BorderBrush = Theme.Stroke;
            surface.BorderThickness = new Thickness(blurred ? 0 : 1);
            surface.CornerRadius = new CornerRadius(blurred ? 0 : 14);
        });
        Render();
    }

    public async Task RefreshCodexAsync() => await RefreshAsync(force: true);

    /// <summary>Codex every call; Claude and Gemini at most every 5 minutes (Claude's endpoint rate-limits); Grok every 30 minutes.</summary>
    public async Task RefreshAsync(bool force = false)
    {
        if (refreshing) { return; }
        refreshing = true;
        status.Text = "Refreshing…";
        try
        {
            await Read("codex", TimeSpan.Zero, force, async () =>
            {
                try { return ([], await ProbeProgram.RunAsync(["--output", snapshotsPath]) == 0 ? "" : "Codex did not return a usable quota snapshot."); }
                catch (Exception) { return ([], "Codex refresh failed."); }
            });
            await Read("claude", TimeSpan.FromMinutes(5), force, ProviderFetcher.FetchClaudeAsync);
            await Read("grok", TimeSpan.FromMinutes(30), force, ProviderFetcher.FetchGrokAsync);
            await Read("gemini", TimeSpan.FromMinutes(5), force, ProviderFetcher.FetchGeminiAsync);
            History.Compact(snapshotsPath, DateTimeOffset.UtcNow);
            status.Text = $"Updated {DateTime.Now:HH:mm}";
        }
        finally { refreshing = false; }
        // Rebuilding the settings page mid-use would move focus, so only the strip updates there.
        if (showingSettings) { Publish(); } else { Render(); }
    }

    private async Task Read(string provider, TimeSpan every, bool force, Func<Task<(List<Snapshot> Snapshots, string Status)>> fetch)
    {
        if (!AppSettings.Current.For(provider).Enabled) { return; }
        var now = DateTimeOffset.UtcNow;
        if (!force && lastRead.TryGetValue(provider, out var last) && now - last < every) { return; }
        lastRead[provider] = now;
        try
        {
            var (snapshots, message) = await fetch();
            if (snapshots.Count > 0 && AppSettings.Current.For(provider).Enabled)
            {
                ProviderFetcher.AppendReport(snapshotsPath, snapshots);
                message = "";
            }
            notes[provider] = message == "ok" ? "" : message;
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException
            or InvalidOperationException or ArgumentException)
        {
            notes[provider] = "Quota refresh could not complete. Try again.";
        }
    }

    private IReadOnlyList<Snapshot> cachedSnapshots = [];

    internal IReadOnlyList<Snapshot> ReadSnapshots() =>
        cachedSnapshots = SnapshotReader.Read(snapshotsPath, cachedSnapshots);

    public string CurrentTrayText() => Forecast.TrayText(ReadSnapshots());

    private void Publish() => TrayTextChanged?.Invoke(this, CurrentTrayText());

    internal void OpenSettings() => ShowSettings(true);

    private void ShowSettings(bool show)
    {
        showingSettings = show;
        Render();
        scroll.ScrollToTop();
    }

    private void Render()
    {
        header.Content = BuildHeader();
        body.Children.Clear();
        var snapshots = ReadSnapshots();
        if (showingSettings)
        {
            SettingsView.Build(body, snapshots, SettingsChanged);
        }
        else
        {
            var shown = ProviderInfo.All.Where(p => AppSettings.Current.For(p.Key) is { Enabled: true, OnDashboard: true }).ToList();
            foreach (var provider in shown) { body.Children.Add(ProviderCard(provider, QuotaWindow.For(provider.Key, snapshots), snapshots.Any(s => s.Provider == provider.Key))); }
            if (shown.Count == 0) { body.Children.Add(Theme.CardOf(Theme.Label("No providers on the dashboard. Open settings to add one.", 12, Theme.Secondary))); }
        }
        Publish();
    }

    private void SettingsChanged(bool providerSwitchedOn)
    {
        var saved = AppSettings.Current.Save();
        var offset = scroll.VerticalOffset;
        Render();
        scroll.ScrollToVerticalOffset(offset);
        if (!saved) { status.Text = "Settings could not be saved"; }
        if (providerSwitchedOn) { _ = RefreshAsync(force: true); }
    }

    private UIElement BuildHeader()
    {
        var row = new Grid();
        var actions = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HAlign.Right };
        row.Children.Add(actions);
        var title = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HAlign.Left };
        row.Children.Add(title);
        if (showingSettings)
        {
            var back = Theme.IconButton("", "Back to dashboard", () => ShowSettings(false));
            back.Margin = new Thickness(0, 0, 10, 0);
            title.Children.Add(back);
            title.Children.Add(Theme.Label("Settings", 15, Theme.Text, bold: true));
        }
        else
        {
            title.Children.Add(new TextBlock { Text = "", FontFamily = Theme.Icons, FontSize = 16, Foreground = Theme.Accent, Margin = new Thickness(0, 0, 9, 0), VerticalAlignment = VerticalAlignment.Center });
            var name = Theme.Label("ReserveGauge", 15, Theme.Text, bold: true);
            // Room below the baseline, or the layout trims the descender at 150% scaling.
            name.Padding = new Thickness(0, 0, 0, 2);
            title.Children.Add(name);
            actions.Children.Add(Theme.IconButton("", "Refresh", () => _ = RefreshAsync(force: true)));
            actions.Children.Add(Theme.IconButton("", "Settings", () => ShowSettings(true)));
        }
        actions.Children.Add(Theme.IconButton("", "Close (ReserveGauge keeps running)", Hide));
        return row;
    }

    private Border BuildFooter()
    {
        var row = new DockPanel();
        var right = new StackPanel { Orientation = Orientation.Horizontal };
        DockPanel.SetDock(right, Dock.Right);
        right.Children.Add(Theme.Label("Forecasts are estimates", 11, Theme.Tertiary));
        right.Children.Add(Theme.TextButton("Quit", () => RequestExit?.Invoke(this, EventArgs.Empty)));
        row.Children.Add(right);
        row.Children.Add(status);
        return new Border { BorderBrush = Theme.Divider, BorderThickness = new Thickness(0, 1, 0, 0), Padding = new Thickness(16, 8, 14, 8), Child = row };
    }

    private Border ProviderCard(ProviderInfo provider, IReadOnlyList<QuotaWindow> windows, bool hasHistory)
    {
        var panel = new StackPanel();
        var top = new DockPanel();
        var worst = windows.Count == 0 ? PaceStatus.NoData : windows.Max(w => w.Forecast.Status);
        var pill = Pill(worst, windows.Count == 0);
        DockPanel.SetDock(pill, Dock.Right);
        top.Children.Add(pill);
        var name = new StackPanel();
        name.Children.Add(Theme.Label(provider.Name, 13, Theme.Text, bold: true));
        if (windows.Count > 0)
        {
            var newest = windows.Max(w => w.Latest.Timestamp);
            var live = DateTimeOffset.UtcNow - newest < TimeSpan.FromMinutes(provider.Key == "grok" ? 40 : 12);
            var fresh = new StackPanel { Orientation = Orientation.Horizontal };
            fresh.Children.Add(Dot(live ? Theme.Safe : Theme.Tertiary, 5));
            fresh.Children.Add(Theme.Label($"{(live ? "live" : $"last read {newest.ToLocalTime():ddd HH:mm}")} · {provider.Source}", 10, Theme.Tertiary));
            name.Children.Add(fresh);
        }
        top.Children.Add(name);
        panel.Children.Add(top);

        if (notes.TryGetValue(provider.Key, out var note) && note.Length > 0) { panel.Children.Add(Spaced(Theme.Label(note, 11, Theme.Secondary), 8)); }
        else if (windows.Count == 0) { panel.Children.Add(Spaced(Theme.Label(hasHistory ? "Awaiting quota refresh." : "Waiting for first reading.", 11, Theme.Secondary), 8)); }
        var idle = windows.MaxBy(w => w.Latest.Timestamp)?.Latest.IdleWindows ?? [];
        foreach (var minutes in idle.Where(m => m < 1_440)) { AddIdleWindow(panel, minutes); }
        foreach (var window in windows) { AddWindow(panel, window); }
        foreach (var minutes in idle.Where(m => m >= 1_440)) { AddIdleWindow(panel, minutes); }
        return Theme.CardOf(panel);
    }

    private static void AddIdleWindow(StackPanel panel, double minutes)
    {
        var line = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 12, 0, 0) };
        var label = Theme.Label(minutes < 1_440 ? $"{minutes / 60:0}h" : $"{minutes / 1_440:0}d", 11, Theme.Secondary);
        label.Width = 48;
        line.Children.Add(label);
        line.Children.Add(Theme.Label("No active window", 11, Theme.Secondary));
        panel.Children.Add(line);
    }

    private static void AddWindow(StackPanel panel, QuotaWindow window)
    {
        var settings = AppSettings.Current;
        var (latest, forecast) = window;
        var colour = Colour(forecast.Status == PaceStatus.NoData ? PaceStatus.Safe : forecast.Status);

        var line = new DockPanel { Margin = new Thickness(0, 12, 0, 5) };
        var reset = new StackPanel { Orientation = Orientation.Horizontal };
        DockPanel.SetDock(reset, Dock.Right);
        reset.Children.Add(new TextBlock { Text = "", FontFamily = Theme.Icons, FontSize = 10, Foreground = Theme.Secondary, Margin = new Thickness(0, 1, 5, 0), VerticalAlignment = VerticalAlignment.Center });
        reset.Children.Add(Theme.Label(ResetPhrase(latest.ResetAt), 10.5, Theme.Secondary));
        line.Children.Add(reset);
        var reading = new StackPanel { Orientation = Orientation.Horizontal };
        var label = Theme.Label(latest.WindowLabel, 11, Theme.Secondary);
        label.Width = 48;
        reading.Children.Add(label);
        reading.Children.Add(Theme.Label($"{settings.Meter(latest.UsedPercent):0}%", 13.5, Theme.Text, bold: true));
        reading.Children.Add(Spaced(Theme.Label(settings.Noun, 10, Theme.Tertiary), 0, 6));
        line.Children.Add(reading);
        panel.Children.Add(line);

        double? projected = forecast.ProjectedUsed is { } p ? settings.Meter(Math.Clamp(p, 0, 100)) : null;
        panel.Children.Add(UsageBar(settings.Meter(latest.UsedPercent), projected, colour));

        var outlook = forecast switch
        {
            { Status: PaceStatus.Limited } => "Limit reached",
            // Far past the limit, a percentage stops meaning anything; the run-out line carries the detail.
            { ProjectedUsed: > 200 } => "Well over pace for this window",
            // As on the Mac, an over-budget forecast shows below zero, so easing off visibly climbs back.
            { ProjectedUsed: { } used } => $"{(forecast.Status == PaceStatus.Safe ? "On track: " : "")}approx {settings.Meter(used):0}% {settings.Noun} at reset",
            _ => "Not enough history to forecast yet",
        };
        var summary = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(1, 6, 0, 0) };
        summary.Children.Add(Dot(forecast.Status == PaceStatus.NoData ? Theme.Neutral : colour, 6));
        if (forecast.Early) { outlook += " · early estimate"; }
        summary.Children.Add(Theme.Label(outlook, 10.5, forecast.Status is PaceStatus.Safe or PaceStatus.NoData ? Theme.Secondary : colour));
        panel.Children.Add(summary);
        if (Forecast.RunOut(window) is { } runOut) { panel.Children.Add(Spaced(Theme.Label(runOut, 10, Theme.Risky, bold: true), 2, 12)); }
    }

    /// <summary>One track: solid up to the level that survives to reset, faint for the slice forecast to change.</summary>
    private static UIElement UsageBar(double now, double? projected, Media.Brush colour)
    {
        now = Math.Clamp(now, 0, 100);
        var stable = Math.Min(now, projected ?? now);
        var upper = Math.Max(now, projected ?? now);
        var bar = new Grid { Height = 8 };
        foreach (var width in new[] { stable, upper - stable, 100 - upper }) { bar.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(Math.Max(0, width), GridUnitType.Star) }); }
        bar.Children.Add(new Border { Background = colour });
        var change = new Border { Background = Theme.Fade(colour, 0.32), BorderBrush = Theme.Text, BorderThickness = new Thickness(upper - stable > 0.4 ? 1.5 : 0, 0, 0, 0) };
        Grid.SetColumn(change, 1); bar.Children.Add(change);
        var rest = new Border { Background = Theme.Track };
        Grid.SetColumn(rest, 2); bar.Children.Add(rest);
        bar.SizeChanged += (_, e) => bar.Clip = new Media.RectangleGeometry(new Rect(e.NewSize), 4, 4);
        System.Windows.Automation.AutomationProperties.SetName(bar, $"{now:0}% {AppSettings.Current.Noun}");
        return bar;
    }

    private static Border Pill(PaceStatus status, bool empty)
    {
        var text = status switch { PaceStatus.Safe => "Safe", PaceStatus.Watch => "Watch", PaceStatus.Risky => "At risk", PaceStatus.LimitLikely => "Limit likely", PaceStatus.Limited => "Limited", _ => empty ? "No data" : "Tracking" };
        var colour = status == PaceStatus.NoData ? Theme.Secondary : Colour(status);
        var row = new StackPanel { Orientation = Orientation.Horizontal };
        row.Children.Add(Dot(colour, 6));
        row.Children.Add(Theme.Label(text, 11, colour, bold: true));
        return new Border { Background = Theme.Fade(colour, 0.16), BorderBrush = Theme.Fade(colour, 0.45), BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(11), Padding = new Thickness(9, 2, 10, 3), VerticalAlignment = VerticalAlignment.Top, HorizontalAlignment = HAlign.Right, Child = row };
    }

    private static Media.Brush Colour(PaceStatus status) => status switch { PaceStatus.Safe => Theme.Safe, PaceStatus.Watch => Theme.Watch, PaceStatus.Risky or PaceStatus.LimitLikely => Theme.Risky, PaceStatus.Limited => Theme.Limited, _ => Theme.Neutral };

    private static System.Windows.Shapes.Ellipse Dot(Media.Brush colour, double size) => new() { Width = size, Height = size, Fill = colour, Margin = new Thickness(0, 1, 5, 0), VerticalAlignment = VerticalAlignment.Center };

    private static T Spaced<T>(T element, double top, double left = 0) where T : FrameworkElement { element.Margin = new Thickness(left, top, 0, 0); return element; }

    private static string ResetPhrase(DateTimeOffset reset)
    {
        var local = reset.ToLocalTime();
        var left = reset - DateTimeOffset.UtcNow;
        if (left <= TimeSpan.Zero) { return "reset due"; }
        var when = local.Date == DateTime.Today ? $"{local:HH:mm} today" : left.TotalDays < 7 ? $"{local:ddd HH:mm}" : $"{local:d MMM}";
        return $"{when} ({Span(left)})";
    }

    internal static string Span(TimeSpan left) => Forecast.Span(left);
}
