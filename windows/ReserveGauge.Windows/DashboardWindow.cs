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
    private readonly string snapshotsPath = AppData.File("snapshots.ndjson");
    private readonly Alerts alerts = Alerts.Default();
    private readonly Dictionary<string, string> notes = new();
    private readonly Dictionary<string, DateTimeOffset> lastRead = new();
    private bool showingSettings;
    private readonly RefreshGate refresh = new();
    private ForecastFocus? focus;
    /// <summary>Moves on when the history is cleared, so a reply that Read was awaiting is not appended
    /// afterwards. The Codex probe writes its own file in a separate process and is not covered by this.</summary>
    private int historyGeneration;

    private static readonly Lazy<Media.Imaging.BitmapImage> AppIcon = new(() =>
    {
        var image = new Media.Imaging.BitmapImage();
        image.BeginInit();
        image.StreamSource = typeof(DashboardWindow).Assembly.GetManifestResourceStream("app-icon-256.png");
        image.CacheOption = Media.Imaging.BitmapCacheOption.OnLoad;
        image.EndInit();
        image.Freeze();
        return image;
    });
    // One card for the life of the app, re-added on each render, so it remembers which agents have finished.
    private readonly AgentsCard agents = new();
    private static readonly Lazy<UsageLog> UsageLog = new(ReserveGauge.Windows.UsageLog.Default);
    private UsageSummary? usage;
    private bool usageReading;
    private DateTimeOffset usageReadAt = DateTimeOffset.MinValue;

    public event EventHandler<string>? TrayTextChanged;
    /// <summary>A notification to show: one alert, or several combined.</summary>
    internal event EventHandler<Alert>? AlertRaised;
    public event EventHandler? RequestExit;

    private DateTime clickedOffAt = DateTime.MinValue;

    /// <summary>
    /// True just after a click elsewhere put the dashboard away. A click on the taskbar readings lands here first,
    /// so that click means close, not open again.
    /// </summary>
    internal bool JustClickedOff => DateTime.UtcNow - clickedOffAt < TimeSpan.FromMilliseconds(500);

    private const uint OwnerOf = 4; // GW_OWNER

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern IntPtr GetForegroundWindow();

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern IntPtr GetWindow(IntPtr window, uint relation);

    public DashboardWindow()
    {
        // Closing only hides the dashboard, so the strip stays put. Quit and the tray menu exit.
        Closing += (_, e) => { e.Cancel = true; Hide(); };
        // Like the Mac popover, clicking anywhere else puts it away. Checked once the click has settled, so a
        // dialog the dashboard opened (Save for an export) keeps it open.
        Deactivated += (_, _) => Dispatcher.BeginInvoke(System.Windows.Threading.DispatcherPriority.Input, () =>
        {
            if (!IsVisible || IsActive) { return; }
            var handle = new System.Windows.Interop.WindowInteropHelper(this).Handle;
            var front = GetForegroundWindow();
            if (front != IntPtr.Zero && GetWindow(front, OwnerOf) == handle) { return; }
            clickedOffAt = DateTime.UtcNow;
            Hide();
        });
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
        SmoothScroll.Attach(scroll);
        // Reopened, it shows the latest readings (a closed dashboard is not redrawn) from the top, like the Mac popover.
        IsVisibleChanged += (_, e) => { if (e.NewValue is true) { Render(); scroll.ScrollToTop(); } };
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
        if (refresh.Running) { return; }
        // Demo mode polls nothing and writes nothing: its readings are generated on each read.
        if (AppSettings.Current.DemoMode) { CheckAlerts(); if (showingSettings || !IsVisible) { Publish(); } else { Render(); } return; }
        refresh.Start();
        status.Text = "Refreshing…";
        (bool RunFollowUp, bool PublishCurrent) finished;
        try
        {
            await Read("codex", TimeSpan.Zero, force, async () =>
            {
                try { return ([], await ProbeProgram.RunAsync(["--output", snapshotsPath]) == 0 ? "" : "Codex did not return a usable quota snapshot."); }
                catch (Exception) { return ([], "Codex refresh failed."); }
            });
            await RefreshCodexBanked(force);
            await Read("claude", TimeSpan.FromMinutes(5), force, ProviderFetcher.FetchClaudeAsync);
            await Read("grok", TimeSpan.FromMinutes(30), force, ProviderFetcher.FetchGrokAsync);
            await Read("gemini", TimeSpan.FromMinutes(5), force, ProviderFetcher.FetchGeminiAsync);
            History.Compact(snapshotsPath, DateTimeOffset.UtcNow);
            status.Text = $"Updated {DateTime.Now:HH:mm}";
        }
        finally
        {
            finished = refresh.Finish();
            // The history was reset mid-refresh: what this run read may be gone, so read again before showing anything.
            // Not forced: the reset cleared lastRead, so each provider not read since then is read now and one already
            // read since is not asked twice (Claude's endpoint rate-limits).
            if (finished.RunFollowUp) { _ = RefreshAsync(); }
        }
        if (!finished.PublishCurrent) { return; }
        CheckAlerts();
        // Rebuilding the settings page mid-use would move focus, so only the strip updates there.
        // Closed, only the strip and tray need the new readings: rebuilding the page would also rescan this PC's
        // usage logs every minute. Opening it rebuilds it.
        if (showingSettings || !IsVisible) { Publish(); } else { Render(); }
    }

    /// <summary>Codex saved resets change rarely, so they are read at most every 5 minutes.</summary>
    private async Task RefreshCodexBanked(bool force)
    {
        if (!AppSettings.Current.For("codex").Enabled) { Banked.Codex.Clear(); return; }
        var now = DateTimeOffset.UtcNow;
        if (!force && lastRead.TryGetValue("codex-banked", out var last) && now - last < TimeSpan.FromMinutes(5)) { return; }
        lastRead["codex-banked"] = now;
        await Banked.RefreshCodexAsync();
    }

    private async Task Read(string provider, TimeSpan every, bool force, Func<Task<(List<Snapshot> Snapshots, string Status)>> fetch)
    {
        if (!AppSettings.Current.For(provider).Enabled) { return; }
        var now = DateTimeOffset.UtcNow;
        // Claude's usage endpoint rate-limits: never poll during a 429 back-off, and space forced reads at least a minute apart.
        if (provider == "claude" && now < ProviderFetcher.ClaudeBackoffUntil) { return; }
        if (provider == "claude" && force) { every = TimeSpan.FromMinutes(1); force = false; }
        if (!force && lastRead.TryGetValue(provider, out var last) && now - last < every) { return; }
        lastRead[provider] = now;
        var generation = historyGeneration;
        try
        {
            var (snapshots, message) = await fetch();
            // A slow reply must not bring back cleared history, write during demo mode or after its provider was switched off.
            if (snapshots.Count > 0 && CanPersist(generation, historyGeneration, AppSettings.Current.DemoMode, AppSettings.Current.For(provider).Enabled))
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

    /// <summary>A fetched reply is written only if the history was not reset while it was awaited, demo mode is off and
    /// its provider is still switched on.</summary>
    internal static bool CanPersist(int capturedGeneration, int currentGeneration, bool demoMode, bool providerEnabled) =>
        capturedGeneration == currentGeneration && !demoMode && providerEnabled;

    /// <summary>Runs every refresh, about once a minute, which is also how soon a reset reminder goes after its reset.</summary>
    private void CheckAlerts()
    {
        if (Alerts.Combine(alerts.Evaluate(AppSettings.Current, ReadSnapshots(), DateTimeOffset.UtcNow)) is { } alert) { AlertRaised?.Invoke(this, alert); }
    }

    private IReadOnlyList<Snapshot> cachedSnapshots = [];

    /// <summary>The readings everything shows: the demo's in demo mode, otherwise the saved history.</summary>
    internal IReadOnlyList<Snapshot> ReadSnapshots() => AppSettings.Current.DemoMode ? Demo.Snapshots(DateTimeOffset.UtcNow) : ReadStoredSnapshots();

    /// <summary>The quota history, reread only when the file has changed: the strip, tray and page all ask for it.</summary>
    internal IReadOnlyList<Snapshot> ReadStoredSnapshots()
    {
        var file = new FileInfo(snapshotsPath);
        var stamp = file.Exists ? (file.Length, file.LastWriteTimeUtc) : (0L, DateTime.MinValue);
        if (stamp == snapshotsStamp) { return cachedSnapshots; }
        var read = SnapshotReader.Read(snapshotsPath, cachedSnapshots);
        // A busy file hands back the previous readings; leave the stamp so the next call tries again.
        if (!ReferenceEquals(read, cachedSnapshots)) { snapshotsStamp = stamp; }
        return cachedSnapshots = read;
    }

    private (long Length, DateTime Written) snapshotsStamp;

    public string CurrentTrayText() => AppSettings.Current.DemoMode ? Trim("Demo · " + Forecast.TrayText(ReadSnapshots())) : Forecast.TrayText(ReadSnapshots());

    /// <summary>The tray tooltip holds 63 characters.</summary>
    private static string Trim(string text) => text.Length <= 63 ? text : text[..63];

    private void Publish() => TrayTextChanged?.Invoke(this, CurrentTrayText());

    internal void OpenSettings() => ShowSettings(true);

    /// <summary>For the settings page's history tools. None of them run in demo mode.</summary>
    internal bool ExportHistory(string destination) => !AppSettings.Current.DemoMode && HistoryTools.ExportCsv(ReadStoredSnapshots(), destination);

    internal bool ResetHistory()
    {
        if (AppSettings.Current.DemoMode || !HistoryTools.ResetHistory(snapshotsPath)) { return false; }
        historyGeneration++;
        // Read every provider again now, rather than waiting out their polling intervals, and drop the cached readings.
        lastRead.Clear();
        snapshotsStamp = default;
        cachedSnapshots = [];
        if (refresh.Reset()) { _ = RefreshAsync(force: true); }
        return true;
    }

    internal string Diagnostics() => HistoryTools.Diagnostics(AppSettings.Current, ReadSnapshots(), notes, DateTimeOffset.UtcNow);

    private void ShowSettings(bool show)
    {
        showingSettings = show;
        Render();
        scroll.ScrollToTop();
    }

    private void Render()
    {
        header.Content = BuildHeader();
        if (AppSettings.Current.DemoMode) { status.Text = "Demo data"; }
        body.Children.Clear();
        var snapshots = ReadSnapshots();
        if (showingSettings)
        {
            SettingsView.Build(body, snapshots, this, SettingsChanged);
        }
        else
        {
            var settings = AppSettings.Current;
            var shown = ProviderInfo.All.Where(p => settings.For(p.Key) is { Enabled: true, OnDashboard: true }).ToList();
            // Live agents sit above usage, as on the Mac.
            if (shown.Count > 0 && settings.Shows("agents")) { agents.Show(shown); body.Children.Add(agents); }
            var cards = shown.Select(p => (Provider: p, Windows: QuotaWindow.For(p.Key, snapshots, includePartnerGroups: settings.ShowAntigravityPartnerModels))).ToList();
            foreach (var (provider, windows) in cards)
            {
                var onlyHiddenPartnerGroups = provider.Key == "gemini" && windows.Count == 0 && !settings.ShowAntigravityPartnerModels
                    && QuotaWindow.For("gemini", snapshots, includePartnerGroups: true).Count > 0;
                body.Children.Add(ProviderCard(provider, windows, snapshots.Any(s => s.Provider == provider.Key), onlyHiddenPartnerGroups));
            }
            if (cards.Any(card => card.Windows.Count > 0))
            {
                if (settings.Shows("forecast")) { body.Children.Add(ForecastCard.Build(cards, snapshots, focus, Focus)); }
                // What-ifs follow the window the forecast card shows, as on the Mac.
                if (settings.Shows("scenarios") && ForecastCard.Pick(cards, focus) is { } pick && Scenarios.Card(pick.Provider.Key, pick.Window) is { } whatIfs) { body.Children.Add(whatIfs); }
                if (settings.Shows("recommendations") && Sections.RecommendationCard(cards) is { } advice) { body.Children.Add(advice); }
                if (settings.Shows("extraUsage") && !settings.DemoMode && shown.Any(p => p.Key == "claude") && Sections.OverageCard(ProviderFetcher.ClaudeOverage) is { } overage) { body.Children.Add(overage); }
            }
            AddUsageCards(shown, settings);
            if (shown.Count == 0) { body.Children.Add(Theme.CardOf(Theme.Label("No providers on the dashboard. Open settings to add one.", 12, Theme.Secondary))); }
        }
        Publish();
    }

    /// <summary>Trends and Daily usage, from this PC's transcripts. The first scan of a large history takes seconds,
    /// so it runs off the UI thread and the cards appear when it lands; later scans only read appended lines.</summary>
    private void AddUsageCards(IReadOnlyList<ProviderInfo> shown, AppSettings settings)
    {
        var wantsTrends = settings.Shows("trends");
        var wantsDaily = settings.Shows("dailyUsage");
        if (!(wantsTrends || wantsDaily) || !shown.Any(p => p.Key is "claude" or "codex")) { return; }
        // The demo's week of usage; this PC's logs and the usage cache are left alone.
        if ((settings.DemoMode ? Demo.Usage(DateTimeOffset.Now) : usage) is { } summary)
        {
            if (wantsTrends) { body.Children.Add(UsageCards.Trends(shown, summary)); }
            if (wantsDaily) { body.Children.Add(UsageCards.Daily(shown, summary)); }
        }
        else
        {
            body.Children.Add(Theme.CardOf(Theme.Label("Reading this PC's usage logs…", 11, Theme.Tertiary)));
        }
        if (settings.DemoMode || usageReading || DateTimeOffset.UtcNow - usageReadAt < TimeSpan.FromMinutes(1)) { return; }
        usageReading = true;
        // Render can run in the constructor, before WPF installs its synchronisation context, so land via the Dispatcher.
        _ = Task.Run(() => UsageLog.Value.Read(DateTimeOffset.Now)).ContinueWith(task => Dispatcher.InvokeAsync(() =>
        {
            usageReading = false;
            usageReadAt = DateTimeOffset.UtcNow;
            if (task.IsCompletedSuccessfully) { usage = task.Result; }
            if (!showingSettings && IsVisible) { var offset = scroll.VerticalOffset; Render(); scroll.ScrollToVerticalOffset(offset); }
        }), TaskScheduler.Default);
    }

    /// <summary>Pins the forecast card to a window, or back to auto with null, keeping the scroll position.</summary>
    private void Focus(ForecastFocus? chosen)
    {
        focus = chosen;
        var offset = scroll.VerticalOffset;
        Render();
        scroll.ScrollToVerticalOffset(offset);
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
            // The app icon beside the name, as the Mac header now shows it.
            title.Children.Add(new System.Windows.Controls.Image { Source = AppIcon.Value, Width = 26, Height = 26, Margin = new Thickness(0, 0, 9, 0), VerticalAlignment = VerticalAlignment.Center });
            var name = Theme.Label("ReserveGauge", 16, Theme.Text, bold: true);
            // Room below the baseline, or the layout trims the descender at 150% scaling.
            name.Padding = new Thickness(0, 0, 0, 2);
            title.Children.Add(name);
            if (AppSettings.Current.DemoMode)
            {
                var demo = new Border { Background = Theme.Fade(Theme.Accent, 0.18), CornerRadius = new CornerRadius(6), Padding = new Thickness(7, 2, 7, 2), Margin = new Thickness(9, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center, Child = Theme.Label("Demo", 11, Theme.Accent, bold: true), ToolTip = "Example data. Turn off demo mode in Settings to see your own." };
                title.Children.Add(demo);
            }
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
        right.Children.Add(UpdateButton());
        right.Children.Add(Theme.TextButton("Quit", () => RequestExit?.Invoke(this, EventArgs.Empty)));
        row.Children.Add(right);
        row.Children.Add(status);
        return new Border { BorderBrush = Theme.Divider, BorderThickness = new Thickness(0, 1, 0, 0), Padding = new Thickness(16, 8, 14, 8), Child = row };
    }

    /// <summary>Downloads and installs the newer version, then hands over to it. Falls back to the download page
    /// for a development build or a release without a checked download.</summary>
    internal async Task UpdateNowAsync()
    {
        if (await Updates.InstallNowAsync()) { RequestExit?.Invoke(this, EventArgs.Empty); }
    }

    /// <summary>As on the Mac, plain text beside Quit that turns blue when an update is out. It checks only when clicked,
    /// and a second click installs the update.</summary>
    private System.Windows.Controls.Button UpdateButton()
    {
        var button = Theme.PlainButton("Check for updates", () =>
        {
            if (Updates.Last?.Newer is null) { _ = Updates.CheckNowAsync(); }
            else if (Updates.InstallProblem is not null || !Updates.CanInstall) { Updates.OpenPage(); }
            else { _ = UpdateNowAsync(); }
        });
        void Show()
        {
            var newer = Updates.Last?.Newer;
            button.Content = Updates.Installing ? "Updating..." : Updates.Checking ? "Checking..."
                : newer is not null ? Updates.InstallProblem is not null ? "Update failed" : $"Update to {newer}"
                : Updates.Last is null ? "Check for updates" : Updates.Last.Value.Latest ? "Up to date" : "Could not check";
            button.IsEnabled = !Updates.Checking && !Updates.Installing;
            button.Foreground = Updates.InstallProblem is not null && newer is not null ? Theme.Risky : newer is not null ? Theme.Accent : Updates.Checking ? Theme.Tertiary : Theme.Secondary;
            button.ToolTip = newer is null ? Updates.Last is null ? null : "Check again"
                : Updates.InstallProblem is { } problem ? $"{problem} Click to open the download page."
                : Updates.CanInstall ? "Downloads and installs it, then restarts ReserveGauge" : "Opens the release page to download it";
        }
        Updates.Changed += Show;
        Show();
        return button;
    }

    private Border ProviderCard(ProviderInfo provider, IReadOnlyList<QuotaWindow> windows, bool hasHistory, bool onlyHiddenPartnerGroups = false)
    {
        var panel = new StackPanel();
        var top = new DockPanel();
        var worst = windows.Count == 0 ? PaceStatus.NoData : windows.Max(w => w.Forecast.Status);
        var pill = Pill(worst, windows.Count == 0);
        DockPanel.SetDock(pill, Dock.Right);
        top.Children.Add(pill);
        var name = new StackPanel();
        var titled = new StackPanel { Orientation = Orientation.Horizontal };
        var mark = Logos.For(provider.Key, light: false);
        mark.Margin = new Thickness(0, 0, 7, 0);
        titled.Children.Add(mark);
        titled.Children.Add(Theme.Label(provider.Name, 13, Theme.Text, bold: true));
        name.Children.Add(titled);
        if (windows.Count > 0)
        {
            var newest = windows.Max(w => w.Latest.Timestamp);
            var age = DateTimeOffset.UtcNow - newest;
            var live = age < TimeSpan.FromMinutes(provider.Key == "grok" ? 40 : 12);
            // As the Mac's reading label: green "live" or "as of 2h 5m ago", then the source, under the name past the mark.
            var fresh = AppSettings.Current.DemoMode ? Theme.Label("demo", 9.5, Theme.Tertiary)
                : Theme.Label($"{(live ? "live" : $"as of {Forecast.Span(age)} ago")} · {provider.Source}", 9.5, live ? Theme.Safe : Theme.Tertiary);
            fresh.Margin = new Thickness(Logos.Size + 7, 1, 0, 0);
            name.Children.Add(fresh);
        }
        top.Children.Add(name);
        panel.Children.Add(top);

        if (notes.TryGetValue(provider.Key, out var note) && note.Length > 0) { panel.Children.Add(Spaced(Theme.Label(note, 11, Theme.Secondary), 8)); }
        else if (onlyHiddenPartnerGroups) { panel.Children.Add(Spaced(Theme.Label("No quota reported for visible model groups.", 11, Theme.Secondary), 8)); }
        else if (windows.Count == 0) { panel.Children.Add(Spaced(Theme.Label(hasHistory ? "Awaiting quota refresh." : "Waiting for first reading.", 11, Theme.Secondary), 8)); }
        if (windows.Any(w => w.Latest.LimitId is not null))
        {
            AddGroups(panel, windows, provider);
            return Theme.CardOf(panel);
        }
        var idle = windows.MaxBy(w => w.Latest.Timestamp)?.Latest.IdleWindows ?? [];
        foreach (var minutes in idle.Where(m => m < 1_440)) { AddIdleWindow(panel, minutes); }
        foreach (var window in windows) { AddWindow(panel, window, provider); }
        foreach (var minutes in idle.Where(m => m >= 1_440)) { AddIdleWindow(panel, minutes); }
        AddBankedResets(panel, provider);
        return Theme.CardOf(panel);
    }

    /// <summary>The Mac's "Resets banked" line, for the account signed in now. Hidden when there are none and in demo mode.</summary>
    private static void AddBankedResets(StackPanel panel, ProviderInfo provider)
    {
        if (AppSettings.Current.DemoMode || Banked.For(provider.Key)?.Line() is not { } text) { return; }
        var line = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(2, 10, 0, 0), ToolTip = BankedResets.Explanation, Background = Media.Brushes.Transparent };
        line.Children.Add(Spaced(Theme.Glyph("", 10, Theme.Tertiary), 1, 0));
        var words = Theme.Label(text, 10.5, Theme.Secondary);
        words.Margin = new Thickness(5, 0, 0, 0);
        words.TextWrapping = TextWrapping.Wrap;
        line.Children.Add(words);
        System.Windows.Automation.AutomationProperties.SetName(line, $"{text}. {BankedResets.Explanation}");
        panel.Children.Add(line);
    }

    /// <summary>Antigravity's model groups, each under its own name, with its own status when there are several.</summary>
    private static void AddGroups(StackPanel panel, IReadOnlyList<QuotaWindow> windows, ProviderInfo provider)
    {
        var groups = windows.GroupBy(w => w.Latest.LimitId ?? "").ToList();
        foreach (var group in groups)
        {
            if (group != groups[0]) { panel.Children.Add(new Border { Height = 1, Background = Theme.Divider, Margin = new Thickness(0, 14, 0, 0) }); }
            var heading = new DockPanel { Margin = new Thickness(0, 12, 0, 0) };
            if (groups.Count > 1)
            {
                var status = Pill(group.Max(w => w.Forecast.Status), false);
                DockPanel.SetDock(status, Dock.Right);
                heading.Children.Add(status);
            }
            var name = group.First().Latest.LimitName ?? group.Key;
            var title = Theme.Label(name, 11, Theme.Text, bold: true);
            title.VerticalAlignment = VerticalAlignment.Center;
            heading.Children.Add(title);
            panel.Children.Add(heading);
            foreach (var window in group) { AddWindow(panel, window, provider); }
        }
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

    private static void AddWindow(StackPanel panel, QuotaWindow window, ProviderInfo provider)
    {
        var settings = AppSettings.Current;
        var (latest, forecast) = window;
        var colour = Colour(forecast.Status == PaceStatus.NoData ? PaceStatus.Safe : forecast.Status);
        // Bars wear the provider's own colour, as on the taskbar strip; the pill, glyph and warning text carry the status.
        var brand = ProviderBrush(provider);

        var line = new DockPanel { Margin = new Thickness(0, 12, 0, 5) };
        var reset = new StackPanel { Orientation = Orientation.Horizontal };
        DockPanel.SetDock(reset, Dock.Right);
        reset.Children.Add(Spaced(Theme.Glyph("\uE823", 10, Theme.Secondary), 1, 0));
        reset.Children.Add(Spaced(Theme.Number(ResetPhrase(latest.ResetAt), 10.5, Theme.Secondary), 0, 5));
        line.Children.Add(reset);
        var reading = new StackPanel { Orientation = Orientation.Horizontal };
        var label = Theme.Label(latest.WindowLabel, 11, Theme.Secondary);
        label.Width = 48;
        reading.Children.Add(label);
        reading.Children.Add(Theme.Number($"{settings.Meter(latest.UsedPercent):0}%", 14, Theme.Text, bold: true));
        reading.Children.Add(Spaced(Theme.Label(settings.Noun, 10, Theme.Tertiary), 1, 5));
        line.Children.Add(reading);
        panel.Children.Add(line);

        double? projected = forecast.ProjectedUsed is { } p ? settings.Meter(Math.Clamp(p, 0, 100)) : null;
        panel.Children.Add(UsageBar(settings.Meter(latest.UsedPercent), projected, brand));

        if (Outlook(window) is not { } outlook) { return; }
        var tone = Forecast.RunOutAt(window) is not null ? Theme.Risky : forecast.Status == PaceStatus.Safe ? Theme.Secondary : colour;
        panel.Children.Add(Spaced(Theme.Label(outlook, 10.5, tone, bold: true), 7, 1));
    }

    /// <summary>One line on where the window is heading, worded as the Mac (v1.0.135): the run-out time when the
    /// limit comes first, otherwise what is left at reset. Limited and unforecast windows say nothing, since the pill
    /// covers them, and a calm, idle short window says nothing because "Approx. 100% left" is noise there.</summary>
    internal static string? Outlook(QuotaWindow window)
    {
        var settings = AppSettings.Current;
        var (latest, forecast) = window;
        if (forecast.Status is PaceStatus.Limited or PaceStatus.NoData || forecast.ProjectedUsed is not { } used) { return null; }
        if (latest.WindowDurationMins < 1_440 && forecast.Status == PaceStatus.Safe && used - latest.UsedPercent < 3) { return null; }
        if (Forecast.RunOutAt(window) is { } at) { return $"Runs out {Clock(at)} · {Forecast.Span(latest.ResetAt - at)} early"; }
        return used > 100 ? "Limit likely before reset" : $"Approx. {settings.Meter(used):0}% {settings.Noun} at reset";
    }

    /// <summary>The Mac's clockWithDay: a time today, a weekday within the week, a date beyond.</summary>
    internal static string Clock(DateTimeOffset at) => ResetTimes.Clock(at, DateTimeOffset.Now);

    /// <summary>"Resets 21:00 tomorrow", for a window's reset in a sentence.</summary>
    internal static string Resets(DateTimeOffset reset) => $"Resets {ResetTimes.When(reset, DateTimeOffset.Now)}";

    /// <summary>One capsule, as the Mac draws it: solid and glowing up to the level that survives to reset,
    /// frosted for the slice the forecast says will change, with a bright tick at the forecast level.</summary>
    private static UIElement UsageBar(double now, double? projected, Media.Brush colour)
    {
        now = Math.Clamp(now, 0, 100);
        var stable = Math.Min(now, projected ?? now);
        var upper = Math.Max(now, projected ?? now);
        var bar = new Grid { Height = 9 };
        foreach (var width in new[] { stable, upper - stable, 100 - upper }) { bar.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(Math.Max(0, width), GridUnitType.Star) }); }
        var track = new Border { Background = Theme.Track };
        Grid.SetColumnSpan(track, 3); bar.Children.Add(track);
        var solid = ((Media.SolidColorBrush)colour).Color;
        var fill = new Border
        {
            Background = new Media.LinearGradientBrush(Media.Color.FromArgb(217, solid.R, solid.G, solid.B), solid, 0),
            Effect = new System.Windows.Media.Effects.DropShadowEffect { Color = solid, BlurRadius = 6, ShadowDepth = 0, Opacity = 0.5 },
        };
        // The glow is drawn once and reused, rather than blurred again on every frame of a scroll.
        fill.Loaded += (_, _) => fill.CacheMode = new Media.BitmapCache(Media.VisualTreeHelper.GetDpi(fill).DpiScaleX);
        bar.Children.Add(fill);
        if (upper - stable > 0.4)
        {
            var change = new Grid();
            change.Children.Add(new Border { Background = Theme.Fade(colour, 0.2) });
            change.Children.Add(new Border { Background = new Media.LinearGradientBrush(Media.Color.FromArgb(77, 255, 255, 255), Media.Color.FromArgb(10, 255, 255, 255), 90) });
            Grid.SetColumn(change, 1); bar.Children.Add(change);
        }
        if (projected is { } level)
        {
            // The tick sits at the forecast level: the right edge of the solid part when usage will grow, of the frosted part otherwise.
            var tick = new Border { Width = 1.5, Background = Theme.Fade(Theme.Brush("FFFFFF"), 0.9), HorizontalAlignment = HAlign.Right };
            Grid.SetColumn(tick, Math.Clamp(level, 0, 100) >= now ? 1 : 0);
            bar.Children.Add(tick);
        }
        bar.SizeChanged += (_, e) => bar.Clip = new Media.RectangleGeometry(new Rect(e.NewSize), 4.5, 4.5);
        System.Windows.Automation.AutomationProperties.SetName(bar, $"{now:0}% {AppSettings.Current.Noun}");
        return bar;
    }

    /// <summary>The Mac's status chip (v1.0.135): the label in the status colour on a flat tint of it.</summary>
    internal static Border Pill(PaceStatus status, bool empty)
    {
        var text = status switch { PaceStatus.Safe => "On track", PaceStatus.Watch => "Watch", PaceStatus.Risky => "At risk", PaceStatus.LimitLikely => "Limit likely", PaceStatus.Limited => "Limited", _ => empty ? "No data" : "Tracking" };
        var colour = status == PaceStatus.NoData ? Theme.Secondary : Colour(status);
        return new Border { Background = Theme.Fade(colour, 0.14), CornerRadius = new CornerRadius(6), Padding = new Thickness(8, 3, 8, 3), VerticalAlignment = VerticalAlignment.Top, HorizontalAlignment = HAlign.Right, Child = Theme.Label(text, 11, colour, bold: true) };
    }

    /// <summary>The Mac's quota tints, softer than the taskbar strip's colours so bars and charts read on glass.</summary>
    internal static Media.SolidColorBrush ProviderBrush(ProviderInfo provider) => Theme.Brush(provider.Key switch
    {
        "codex" => "61BFFF",
        "claude" => "F6A17D",
        "grok" => "B7C5D7",
        "gemini" => "9897EF",
        _ => provider.Colour,
    });

    internal static Media.Brush StatusBrush(PaceStatus status) => Colour(status);

    private static Media.Brush Colour(PaceStatus status) => status switch { PaceStatus.Safe => Theme.Safe, PaceStatus.Watch => Theme.Watch, PaceStatus.Risky or PaceStatus.LimitLikely => Theme.Risky, PaceStatus.Limited => Theme.Limited, _ => Theme.Neutral };


    private static T Spaced<T>(T element, double top, double left = 0) where T : FrameworkElement { element.Margin = new Thickness(left, top, 0, 0); return element; }

    private static string ResetPhrase(DateTimeOffset reset)
    {
        var left = reset - DateTimeOffset.UtcNow;
        if (left <= TimeSpan.Zero) { return "reset due"; }
        return $"{ResetTimes.When(reset, DateTimeOffset.Now)} ({Span(left)})";
    }

    internal static string Span(TimeSpan left) => Forecast.Span(left);
}

/// <summary>One refresh at a time. A history reset during a run queues a follow-up run, and the superseded run neither
/// checks alerts nor shows its readings, since what it read may have been cleared.</summary>
internal sealed class RefreshGate
{
    private bool pending;

    internal bool Running { get; private set; }

    internal void Start() => Running = true;

    /// <summary>The history was reset: true to refresh now; false when a run is under way, which reruns once it finishes.</summary>
    internal bool Reset()
    {
        if (!Running) { return true; }
        pending = true;
        return false;
    }

    internal (bool RunFollowUp, bool PublishCurrent) Finish()
    {
        Running = false;
        var rerun = pending;
        pending = false;
        return (rerun, !rerun);
    }
}
