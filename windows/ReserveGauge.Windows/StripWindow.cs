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
    private bool light = Taskbar.IsLight();

    public event EventHandler? Clicked;

    public StripWindow()
    {
        WindowStyle = WindowStyle.None; ResizeMode = ResizeMode.NoResize; AllowsTransparency = true;
        Background = Media.Brushes.Transparent; ShowInTaskbar = false; Topmost = true; ShowActivated = false;
        SizeToContent = SizeToContent.WidthAndHeight;
        Taskbar.KeepOutOfAltTab(this);
        // An all-but-invisible fill takes clicks between and around the readings; hovering lights it
        // like any other taskbar button.
        var idle = new Media.SolidColorBrush(Media.Color.FromArgb(0x01, 0, 0, 0));
        var darkHover = Theme.Brush("1FFFFFFF");
        var lightHover = Theme.Brush("99FFFFFF");
        cells.VerticalAlignment = VerticalAlignment.Center;
        var surface = new Border { Background = idle, CornerRadius = new CornerRadius(6), Padding = new Thickness(6, 0, 6, 0), Cursor = System.Windows.Input.Cursors.Hand, Child = cells };
        surface.MouseEnter += (_, _) => surface.Background = light ? lightHover : darkHover;
        surface.MouseLeave += (_, _) => surface.Background = idle;
        Content = surface;
        MouseLeftButtonUp += (_, _) => Clicked?.Invoke(this, EventArgs.Empty);
        SizeChanged += (_, _) => Place();
        Loaded += (_, _) => Dispatcher.BeginInvoke(Place, DispatcherPriority.ContextIdle);
        // The taskbar reclaims z-order when it is clicked, so re-assert topmost. The same tick follows
        // the tray as it grows and shrinks, and hides the strip behind full-screen apps.
        var follow = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
        follow.Tick += (_, _) =>
        {
            // Redraw when the taskbar changes between light and dark.
            if (Taskbar.IsLight() != light) { light = !light; Update(shown); } else { Place(); }
        };
        follow.Start();
    }

    internal void Update(IReadOnlyList<Snapshot> snapshots)
    {
        shown = snapshots;
        cells.Content = Cells(snapshots, light);
        UpdateLayout();
        Place();
    }

    /// <summary>The strip's cells for the current settings; the settings page previews the same ones.</summary>
    internal static StackPanel Cells(IReadOnlyList<Snapshot> snapshots, bool light = false)
    {
        var settings = AppSettings.Current;
        var row = new StackPanel { Orientation = System.Windows.Controls.Orientation.Horizontal };
        foreach (var provider in ProviderInfo.All)
        {
            if (settings.For(provider.Key) is not { Enabled: true, OnStrip: true }) { continue; }
            var windows = QuotaWindow.For(provider.Key, snapshots);
            var latest = windows.Count == 0 ? null : (settings.StripShowsLongWindow ? windows[^1] : windows[0]).Latest;
            var value = latest is null ? "—" : $"{settings.Meter(latest.UsedPercent):0}% {settings.Noun}";
            var caption = latest is null ? "Usage" : $"{latest.WindowLabel switch { "7d" => "Weekly", "5h" => "Session", var other => other }} · {DashboardWindow.Span(latest.ResetAt - DateTimeOffset.UtcNow)}";
            Add(row, provider.Name, provider.Glyph, Theme.Brush(light ? provider.LightColour : provider.Colour), value, caption, light);
        }
        // With nothing selected the strip must stay visible, or there is nothing left to click.
        if (row.Children.Count == 0) { Add(row, "Open ReserveGauge", "◔", light ? Theme.Brush("2F5FD0") : Theme.Accent, "ReserveGauge", "Open", light); }
        return row;
    }

    private static void Add(StackPanel row, string name, string glyph, Media.Brush accent, string value, string caption, bool light)
    {
        var top = new StackPanel { Orientation = System.Windows.Controls.Orientation.Horizontal, HorizontalAlignment = System.Windows.HorizontalAlignment.Center };
        top.Children.Add(new TextBlock { Text = glyph, Foreground = accent, FontSize = 13, Margin = new Thickness(0, 0, 5, 0), VerticalAlignment = VerticalAlignment.Center });
        top.Children.Add(new TextBlock { Text = value, Foreground = light ? Theme.Brush("1A1A1A") : Media.Brushes.White, FontSize = 13, FontWeight = FontWeights.SemiBold });
        var cell = new StackPanel { Margin = new Thickness(10, 0, 10, 0), VerticalAlignment = VerticalAlignment.Center, ToolTip = name };
        cell.Children.Add(top);
        cell.Children.Add(new TextBlock { Text = caption, Foreground = Theme.Brush(light ? "1F2733" : "C7D0DB"), FontSize = 10, HorizontalAlignment = System.Windows.HorizontalAlignment.Center });
        if (row.Children.Count > 0) { row.Children.Add(new Border { Width = 1, Margin = new Thickness(0, 8, 0, 8), Background = Theme.Brush(light ? "30000000" : "40FFFFFF") }); }
        row.Children.Add(cell);
    }

    private void Place()
    {
        if (PresentationSource.FromVisual(this)?.CompositionTarget is not { } target) { return; }
        var content = (FrameworkElement)Content;
        // As tall as the taskbar, so there is no dead band above or below the readings.
        if (Taskbar.Height() is { } bar) { content.Height = target.TransformFromDevice.Transform(new System.Windows.Point(0, bar)).Y; }
        content.Measure(new System.Windows.Size(double.PositiveInfinity, double.PositiveInfinity));
        var pixels = target.TransformToDevice.Transform(new System.Windows.Point(content.DesiredSize.Width, content.DesiredSize.Height));
        var spot = Taskbar.Locate(new System.Drawing.Size((int)Math.Ceiling(pixels.X), (int)Math.Ceiling(pixels.Y)), new WindowInteropHelper(this).Handle);
        if (spot is not { } found) { Visibility = Visibility.Hidden; return; }
        var position = target.TransformFromDevice.Transform(new System.Windows.Point(found.X, found.Y));
        Left = position.X; Top = position.Y;
        Visibility = Visibility.Visible;
        // Raising the strip while its menu is open would draw it over the menu.
        if (ContextMenu?.IsOpen != true) { Topmost = false; Topmost = true; }
    }
}
