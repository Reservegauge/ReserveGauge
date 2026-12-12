using System.Windows;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Threading;
using Media = System.Windows.Media;

namespace ReserveGauge.Windows;

/// <summary>Always-visible taskbar strip: one cell per provider (quota, window and time to reset). Click opens the dashboard.</summary>
public sealed class StripWindow : Window
{
    private readonly ContentControl cells = new();
    private IReadOnlyList<Snapshot> shown = [];
    private StackPanel[] looks = [];
    private System.Drawing.Point? pressedAt;
    private int pressedLeft;
    private bool dragging;
    private bool light = Taskbar.IsLight();
    private readonly Border surface;
    private bool floating;

    public event EventHandler? Clicked;

    private void Paint() => surface.Background = Theme.Brush((floating, surface.IsMouseOver, light) switch
    {
        (false, false, _) => "01000000",
        (false, true, false) => "1FFFFFFF",
        (false, true, true) => "99FFFFFF",
        (true, false, false) => "F21C1D20",
        (true, true, false) => "FF2B2D31",
        (true, false, true) => "F2F3F3F3",
        (true, true, true) => "FFFFFFFF",
    });

    public StripWindow()
    {
        WindowStyle = WindowStyle.None; ResizeMode = ResizeMode.NoResize;
        // Composited by the graphics card, not a layered window: a layered window is redrawn whole on the processor
        // for every frame of the working-mark animation. The desktop compositor blends the transparent parts.
        SourceInitialized += (_, _) => Compositor.SeeThrough(this);
        Background = Media.Brushes.Transparent; ShowInTaskbar = false; Topmost = true; ShowActivated = false;
        SizeToContent = SizeToContent.WidthAndHeight;
        Taskbar.KeepOutOfAltTab(this);
        // An all-but-invisible fill takes clicks between and around the readings; hovering lights it
        // like any other taskbar button.
        cells.VerticalAlignment = VerticalAlignment.Center;
        surface = new Border { CornerRadius = new CornerRadius(6), Padding = new Thickness(6, 0, 6, 0), Cursor = System.Windows.Input.Cursors.Hand, Child = cells };
        surface.MouseEnter += (_, _) => Paint();
        surface.MouseLeave += (_, _) => Paint();
        Paint();
        Content = surface;
        // A click opens the dashboard; a sideways drag moves the readings along the taskbar.
        MouseLeftButtonDown += (_, _) => Press();
        MouseMove += (_, _) => Drag();
        MouseLeftButtonUp += (_, _) => Release();
        LostMouseCapture += (_, _) => { pressedAt = null; dragging = false; };
        SizeChanged += (_, _) => Place();
        Loaded += (_, _) => Dispatcher.BeginInvoke(Place, DispatcherPriority.ContextIdle);
        // The taskbar reclaims z-order when it is clicked, so re-assert topmost. The same tick follows
        // the tray as it grows and shrinks, and hides the strip behind full-screen apps.
        Taskbar.WatchWindows();
        var follow = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
        follow.Tick += (_, _) =>
        {
            // Redraw when the taskbar changes between light and dark.
            if (Taskbar.IsLight() != light) { light = !light; Paint(); Update(shown); } else { Place(); }
        };
        follow.Start();
        AgentActivity.Changed += (_, _) => Update(shown);
        // Energy Saver turning on or off changes whether the marks move.
        Microsoft.Win32.SystemEvents.PowerModeChanged += (_, e) =>
        {
            if (e.Mode == Microsoft.Win32.PowerModes.StatusChange) { Dispatcher.BeginInvoke(() => Update(shown)); }
        };
    }

    internal void Update(IReadOnlyList<Snapshot> snapshots)
    {
        shown = snapshots;
        var chosen = AppSettings.Current.StripSize;
        StripSize[] offered = chosen == StripSize.Auto ? [StripSize.Full, StripSize.Short, StripSize.Compact, StripSize.Tiny] : [chosen];
        looks = offered.Select(size => Cells(snapshots, light, size)).ToArray();
        Animate();
        cells.Content = looks[0];
        UpdateLayout();
        Place();
    }

    private int DeviceLeft() => PresentationSource.FromVisual(this)?.CompositionTarget is { } target ? (int)Math.Round(target.TransformToDevice.Transform(new System.Windows.Point(Left, 0)).X) : 0;

    private void Press()
    {
        pressedAt = System.Windows.Forms.Cursor.Position;
        pressedLeft = DeviceLeft();
        _ = CaptureMouse();
    }

    private void Drag()
    {
        if (pressedAt is not { } start || PresentationSource.FromVisual(this)?.CompositionTarget is not { } target) { return; }
        var moved = System.Windows.Forms.Cursor.Position.X - start.X;
        dragging |= Math.Abs(moved) > 6;
        if (dragging) { Left = target.TransformFromDevice.Transform(new System.Windows.Point(pressedLeft + moved, 0)).X; }
    }

    private void Release()
    {
        if (pressedAt is null) { return; }
        var moved = dragging;
        var at = DeviceLeft();
        ReleaseMouseCapture();
        pressedAt = null; dragging = false;
        if (!moved) { Clicked?.Invoke(this, EventArgs.Empty); return; }
        if (Taskbar.Bar() is { Width: > 0 } bar)
        {
            AppSettings.Current.StripPosition = StripPosition.Custom;
            AppSettings.Current.StripOffset = Math.Clamp((at - bar.Left) / (double)bar.Width, 0, 1);
            _ = AppSettings.Current.Save();
        }
        Update(shown);
    }

    /// <summary>Whether working marks move: not with Windows animations off, as the Mac honours Reduce Motion, and not
    /// with Energy Saver on, when the battery matters more than the effect. Either way they still show solid colour.</summary>
    private static bool Moving => SystemParameters.ClientAreaAnimation && !Power.SavingEnergy();

    /// <summary>Runs the rising ink only while it can be seen: a working mark is shown and the strip is on screen.</summary>
    private void Animate() => Logos.RunTide(Visibility == Visibility.Visible && Moving && AppSettings.Current.TaskbarActivity
        && Shown(AppSettings.Current, shown).Any(p => AgentActivity.For(p.Key).State == AgentState.Working));

    /// <summary>The providers chosen for the taskbar that have ever given a reading. One that was never
    /// connected would only take room from the app icons; the dashboard says how to connect it.</summary>
    internal static IEnumerable<ProviderInfo> Shown(AppSettings settings, IReadOnlyList<Snapshot> snapshots) =>
        ProviderInfo.All.Where(p => settings.For(p.Key) is { Enabled: true, OnStrip: true } && snapshots.Any(s => s.Provider == p.Key));

    /// <summary>The strip's cells for the current settings; the settings page previews the same ones.</summary>
    internal static StackPanel Cells(IReadOnlyList<Snapshot> snapshots, bool light = false, StripSize size = StripSize.Full)
    {
        var settings = AppSettings.Current;
        var row = new StackPanel { Orientation = System.Windows.Controls.Orientation.Horizontal };
        foreach (var provider in Shown(settings, snapshots))
        {
            // The taskbar watches every Antigravity model group, partner models included, and shows the lowest.
            var windows = QuotaWindow.For(provider.Key, snapshots, includePartnerGroups: true);
            var latest = QuotaWindow.ForStrip(windows, settings.StripShowsLongWindow)?.Latest;
            var named = latest?.LimitName is { Length: > 0 } && windows.Select(w => w.Latest.LimitId).Distinct().Count() > 1
                ? AntigravityGroup.ShortName(latest.LimitName, latest.LimitId) : null;
            var window = latest?.WindowLabel switch { null => "Usage", "7d" => "Weekly", "5h" => "Session", var other => other };
            var reset = latest is null ? null : DashboardWindow.Span(latest.ResetAt - DateTimeOffset.UtcNow);
            var number = latest is null ? "—" : $"{settings.Meter(latest.UsedPercent):0}";
            var percent = latest is null ? number : number + "%";
            var (value, caption) = size switch
            {
                StripSize.Short => (percent, reset ?? "—"),
                StripSize.Compact => (percent, null),
                StripSize.Tiny => (number, null),
                _ => (latest is null ? percent : $"{percent} {settings.Noun}", reset is null ? window : $"{window} · {reset}"),
            };
            // The smaller looks move what they leave out into the tooltip.
            var resetsAt = latest is null || latest.ResetAt <= DateTimeOffset.UtcNow ? "" : $" · resets {ResetTimes.When(latest.ResetAt, DateTimeOffset.Now)}";
            var tip = latest is null || size is StripSize.Full or StripSize.Auto
                ? (named is null ? provider.Name : $"{provider.Name} · {named}") + resetsAt
                : $"{provider.Name}{(named is null ? "" : $" ({named})")}: {percent} {settings.Noun} · {window} · {reset}{resetsAt}";
            // As on the Mac's menu bar, a mark takes its colour, and the rising tide, only while that provider's agents work.
            var activity = AgentActivity.For(provider.Key);
            // "Show activity on the taskbar" off keeps every mark still and neutral, as the Mac's menu bar setting.
            var working = settings.TaskbarActivity && activity.State == AgentState.Working;
            if (working) { tip += activity.Count > 1 ? $", {activity.Count} agents working" : ", agent working"; }
            Add(row, tip, Logos.Strip(provider.Key, light, working, Moving), value, caption, light, size == StripSize.Tiny);
        }
        // With nothing selected the strip must stay visible, or there is nothing left to click.
        if (row.Children.Count == 0) { Add(row, "Open ReserveGauge", Logos.Mark(OpenMark, light ? Theme.Brush("2F5FD0") : Theme.Accent), "Open", null, light, size == StripSize.Tiny); }
        return row;
    }

    /// <summary>Three quarters of a dial, for the cell shown when there is nothing else.</summary>
    private const string OpenMark = "M 7,7 L 7,0 A 7,7 0 1 1 0,7 Z";

    /// <param name="stacked">The narrowest look: the mark sits above its number.</param>
    private static void Add(StackPanel row, string name, FrameworkElement mark, string value, string? caption, bool light, bool stacked)
    {
        var top = new StackPanel { Orientation = stacked ? System.Windows.Controls.Orientation.Vertical : System.Windows.Controls.Orientation.Horizontal, HorizontalAlignment = System.Windows.HorizontalAlignment.Center };
        // Beside a number the mark drops a pixel, onto the middle of the digits rather than of their line box.
        mark.Margin = stacked ? new Thickness(0, 0, 0, 2) : new Thickness(0, 2, 5, 0);
        mark.HorizontalAlignment = System.Windows.HorizontalAlignment.Center;
        mark.VerticalAlignment = VerticalAlignment.Center;
        top.Children.Add(mark);
        top.Children.Add(new TextBlock { Text = value, Foreground = light ? Theme.Brush("1A1A1A") : Media.Brushes.White, FontSize = stacked ? 10 : 13, FontWeight = FontWeights.SemiBold, HorizontalAlignment = System.Windows.HorizontalAlignment.Center });
        var side = (AppSettings.Current.StripSpacing, caption is null) switch
        {
            (StripSpacing.Tight, false) => 4, (StripSpacing.Tight, true) => 2,
            (StripSpacing.Roomy, false) => 16, (StripSpacing.Roomy, true) => 11,
            (_, false) => 10, _ => 6,
        };
        // A fill that cannot be seen still takes the pointer, so the tooltip shows over the gaps too.
        var cell = new StackPanel { Margin = new Thickness(side, 0, side, 0), VerticalAlignment = VerticalAlignment.Center, ToolTip = name, Background = Media.Brushes.Transparent };
        System.Windows.Automation.AutomationProperties.SetName(cell, name);
        // Stacked cells share one width, so marks and dividers fall at even intervals whatever the numbers are.
        if (stacked) { cell.MinWidth = 20; }
        cell.Children.Add(top);
        if (caption is not null) { cell.Children.Add(new TextBlock { Text = caption, Foreground = Theme.Brush(light ? "1F2733" : "C7D0DB"), FontSize = 10, HorizontalAlignment = System.Windows.HorizontalAlignment.Center }); }
        if (row.Children.Count > 0) { row.Children.Add(new Border { Width = 1, MinHeight = 14, Margin = new Thickness(0, 8, 0, 8), VerticalAlignment = caption is null && !stacked ? VerticalAlignment.Center : VerticalAlignment.Stretch, Background = Theme.Brush(light ? "30000000" : "40FFFFFF") }); }
        row.Children.Add(cell);
    }

    private void Place()
    {
        if (pressedAt is not null || looks.Length == 0 || PresentationSource.FromVisual(this)?.CompositionTarget is not { } target) { return; }
        // As tall as the taskbar, so there is no dead band above or below the readings.
        if (Taskbar.Height() is { } bar) { surface.Height = target.TransformFromDevice.Transform(new System.Windows.Point(0, bar)).Y; }
        System.Drawing.Size Pixels(FrameworkElement row)
        {
            row.Measure(new System.Windows.Size(double.PositiveInfinity, double.PositiveInfinity));
            var height = double.IsNaN(surface.Height) ? row.DesiredSize.Height : surface.Height;
            var size = target.TransformToDevice.Transform(new System.Windows.Point(row.DesiredSize.Width + surface.Padding.Left + surface.Padding.Right, height));
            return new System.Drawing.Size((int)Math.Ceiling(size.X), (int)Math.Ceiling(size.Y));
        }
        var spot = Taskbar.Locate(looks.Select(Pixels).ToArray(), new WindowInteropHelper(this).Handle);
        if (spot is not { } found) { Visibility = Visibility.Hidden; Animate(); return; }
        // Off the taskbar there is app content behind the readings, so they need their own backing.
        if (found.Off != floating) { floating = found.Off; Paint(); }
        var chosen = looks[found.Look];
        if (!ReferenceEquals(cells.Content, chosen)) { cells.Content = chosen; }
        var position = target.TransformFromDevice.Transform(new System.Windows.Point(found.At.X, found.At.Y));
        Left = position.X; Top = position.Y;
        Visibility = Visibility.Visible;
        Animate();
        // Raising the strip while its menu is open would draw it over the menu.
        if (ContextMenu?.IsOpen != true && Taskbar.Covers(new WindowInteropHelper(this).Handle)) { Topmost = false; Topmost = true; }
    }
}

internal static class Power
{
    /// <summary>Whether Windows' Energy Saver (Battery Saver) is on.</summary>
    internal static bool SavingEnergy() => GetSystemPowerStatus(out var status) && status.SystemStatusFlag == 1;

    [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
    private struct SystemPowerStatus
    {
        public byte ACLineStatus, BatteryFlag, BatteryLifePercent, SystemStatusFlag;
        public int BatteryLifeTime, BatteryFullLifeTime;
    }

    [System.Runtime.InteropServices.DllImport("kernel32.dll")]
    private static extern bool GetSystemPowerStatus(out SystemPowerStatus status);
}

/// <summary>A borderless window whose transparent pixels show what is behind it, drawn on the graphics card.</summary>
internal static class Compositor
{
    internal static void SeeThrough(Window window)
    {
        var handle = new WindowInteropHelper(window).Handle;
        HwndSource.FromHwnd(handle)!.CompositionTarget.BackgroundColor = Media.Colors.Transparent;
        var all = new Margins { Left = -1, Right = -1, Top = -1, Bottom = -1 };
        _ = DwmExtendFrameIntoClientArea(handle, ref all);
        // No rounded corners or system border: the strip draws its own.
        var square = 1;
        _ = DwmSetWindowAttribute(handle, CornerPreference, ref square, sizeof(int));
        var none = unchecked((int)0xFFFFFFFE);
        _ = DwmSetWindowAttribute(handle, BorderColour, ref none, sizeof(int));
    }

    private const int CornerPreference = 33, BorderColour = 34;

    [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
    private struct Margins { public int Left, Right, Top, Bottom; }

    [System.Runtime.InteropServices.DllImport("dwmapi.dll")]
    private static extern int DwmExtendFrameIntoClientArea(nint window, ref Margins margins);

    [System.Runtime.InteropServices.DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(nint window, int attribute, ref int value, int size);
}
