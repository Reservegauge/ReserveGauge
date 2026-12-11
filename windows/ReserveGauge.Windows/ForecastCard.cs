using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using Media = System.Windows.Media;
using Orientation = System.Windows.Controls.Orientation;
using HAlign = System.Windows.HorizontalAlignment;
using Point = System.Windows.Point;

namespace ReserveGauge.Windows;

/// <summary>A window the person picked to look at in detail. Null means auto: the one most at risk.</summary>
/// <param name="LimitId">The Antigravity model group, or null for a one-quota provider.</param>
internal sealed record ForecastFocus(string Provider, double WindowMins, string? LimitId = null);

internal enum PaceVerdict { Under, On, Over }

/// <summary>The Mac's forecast card (Views/ForecastCard.swift): one quota window in detail, with its range chart.</summary>
internal static class ForecastCard
{
    /// <summary>The pinned window if it still exists, otherwise the one most at risk; the longer window wins a tie,
    /// then the provider listed first, so the card settles on the window that most needs watching.</summary>
    internal static (ProviderInfo Provider, QuotaWindow Window)? Pick(IReadOnlyList<(ProviderInfo Provider, IReadOnlyList<QuotaWindow> Windows)> shown, ForecastFocus? focus)
    {
        var all = shown.SelectMany(card => card.Windows.Select(window => (card.Provider, Window: window))).ToList();
        if (focus is not null && all.FirstOrDefault(item => item.Provider.Key == focus.Provider && item.Window.Latest.WindowDurationMins == focus.WindowMins
                && (focus.LimitId is null || item.Window.Latest.LimitId == focus.LimitId)) is { Window: not null } pinned)
        {
            return pinned;
        }
        // As on the Mac: a spent window first, then the soonest run-out. With nothing running out, the window
        // expected to have least left at reset, so the choice follows the data rather than the card order.
        return all.Count == 0 ? null : all
            .OrderByDescending(item => item.Window.Forecast.Status == PaceStatus.Limited)
            .ThenBy(item => Forecast.RunOutAt(item.Window) ?? DateTimeOffset.MaxValue)
            .ThenByDescending(item => item.Window.Forecast.ProjectedUsed ?? -1)
            .ThenByDescending(item => item.Window.Latest.WindowDurationMins)
            .First();
    }

    /// <summary>Where a provider's tab opens: its longest window, or with several model groups shown, the window most at risk across them.</summary>
    internal static ForecastFocus TabTarget(ProviderInfo provider, IReadOnlyList<QuotaWindow> windows)
    {
        if (windows.Select(w => w.Latest.LimitId).Distinct().Count() > 1 && Pick([(provider, windows)], null) is { } preferred)
        {
            return new ForecastFocus(provider.Key, preferred.Window.Latest.WindowDurationMins, preferred.Window.Latest.LimitId);
        }
        var longest = windows[^1].Latest;
        return new ForecastFocus(provider.Key, longest.WindowDurationMins, longest.LimitId);
    }

    /// <summary>This window's readings only: a reading from before the last reset, or of another model group, belongs to another window.</summary>
    internal static List<Snapshot> Series(QuotaWindow window, IEnumerable<Snapshot> snapshots)
    {
        var latest = window.Latest;
        return snapshots.Where(s => s.Provider == latest.Provider && s.LimitId == latest.LimitId && s.WindowDurationMins == latest.WindowDurationMins
                && (s.ResetAt - latest.ResetAt).Duration() < TimeSpan.FromMinutes(10) && s.Timestamp <= latest.Timestamp)
            .OrderBy(s => s.Timestamp).ToList();
    }

    /// <summary>Usage against an even spread over a multi-day window, within five points either way, as the Mac judges pace.</summary>
    internal static (PaceVerdict Verdict, double Points)? Pace(Snapshot latest, DateTimeOffset now)
    {
        if (latest.WindowDurationMins < 1_440) { return null; }
        var length = TimeSpan.FromMinutes(latest.WindowDurationMins);
        var elapsed = Math.Clamp((now - (latest.ResetAt - length)) / length, 0, 1);
        var points = latest.UsedPercent - elapsed * 100;
        return (points > 5 ? PaceVerdict.Over : points < -5 ? PaceVerdict.Under : PaceVerdict.On, points);
    }

    internal static Border Build(IReadOnlyList<(ProviderInfo Provider, IReadOnlyList<QuotaWindow> Windows)> shown, IReadOnlyList<Snapshot> snapshots, ForecastFocus? focus, Action<ForecastFocus?> choose)
    {
        var panel = new StackPanel();
        if (Pick(shown, focus) is not { } picked) { return Theme.CardOf(Theme.Label("No data for this window yet.", 11, Theme.Secondary)); }
        var (provider, window) = picked;
        var settings = AppSettings.Current;
        var forecast = window.Forecast;
        var latest = window.Latest;
        var now = DateTimeOffset.UtcNow;

        var tabbed = shown.Where(card => card.Windows.Count > 0).ToList();
        if (tabbed.Count > 1)
        {
            var tabs = new UniformGrid { Rows = 1, Margin = new Thickness(0, 0, 0, 12) };
            foreach (var card in tabbed)
            {
                var chosen = card.Provider.Key == provider.Key;
                // Short names, so a logo and name fit a third of the card. Antigravity's strip name is still Gemini.
                var tab = Theme.Segment(card.Provider.DashboardName, "forecast-provider", chosen, () => choose(TabTarget(card.Provider, card.Windows)));
                tab.Margin = new Thickness(0, 0, 4, 0);
                var named = new StackPanel { Orientation = Orientation.Horizontal };
                var mark = Logos.For(card.Provider.Key, light: false);
                mark.Width = mark.Height = 12;
                mark.Margin = new Thickness(0, 0, 6, 0);
                named.Children.Add(mark);
                named.Children.Add(new TextBlock { Text = (string)tab.Content, VerticalAlignment = VerticalAlignment.Center });
                tab.Content = named;
                tabs.Children.Add(tab);
            }
            panel.Children.Add(tabs);
        }

        var header = new DockPanel();
        var picker = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        DockPanel.SetDock(picker, Dock.Right);
        // A pin whose window has gone (a hidden or vanished model group) falls back to auto, and says so.
        var isPinned = focus is not null && provider.Key == focus.Provider && latest.WindowDurationMins == focus.WindowMins
            && (focus.LimitId is null || latest.LimitId == focus.LimitId);
        if (!isPinned)
        {
            picker.Children.Add(Theme.Glyph("", 10, Theme.Accent));
            picker.Children.Add(Spaced(Theme.Label("Auto · most at risk", 10.5, Theme.Accent), 0, 4));
        }
        else
        {
            var auto = Theme.TextButton("Auto", () => choose(null));
            auto.ToolTip = "Follow the window most at risk";
            picker.Children.Add(auto);
        }
        var providerWindows = shown.First(card => card.Provider.Key == provider.Key).Windows;
        // Window choices are for the model group on show, so two groups never list 5h and 7d twice.
        var windows = providerWindows.Where(w => w.Latest.LimitId == latest.LimitId).ToList();
        if (windows.Count > 1)
        {
            var segments = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(8, 0, 0, 0) };
            foreach (var other in windows)
            {
                var mins = other.Latest.WindowDurationMins;
                segments.Children.Add(Theme.Segment(other.Latest.WindowLabel, "forecast-window", mins == latest.WindowDurationMins,
                    () => choose(new ForecastFocus(provider.Key, mins, latest.LimitId))));
            }
            picker.Children.Add(segments);
        }
        header.Children.Add(picker);
        header.Children.Add(Theme.Label($"{provider.Name} {LongName(latest.WindowDurationMins)}", 13, Theme.Text, bold: true));
        panel.Children.Add(header);

        var groups = providerWindows.Where(w => w.Latest.LimitId is not null).GroupBy(w => w.Latest.LimitId!)
            .Select(g => (LimitId: g.Key, LimitName: g.First().Latest.LimitName, Windows: (IReadOnlyList<QuotaWindow>)g.ToList())).ToList();
        if (groups.Count > 1)
        {
            // Wraps rather than clips, however many model groups there are.
            var pills = new WrapPanel { Margin = new Thickness(0, 8, 0, 0) };
            foreach (var group in groups)
            {
                var groupPill = Theme.Segment(AntigravityGroup.ShortName(group.LimitName, group.LimitId), "forecast-group", group.LimitId == latest.LimitId, () =>
                {
                    var target = group.Windows.FirstOrDefault(w => w.Latest.WindowDurationMins == latest.WindowDurationMins)
                        ?? Pick([(provider, group.Windows)], null)?.Window;
                    if (target is not null) { choose(new ForecastFocus(provider.Key, target.Latest.WindowDurationMins, target.Latest.LimitId)); }
                });
                groupPill.ToolTip = group.LimitName ?? group.LimitId;
                groupPill.Margin = new Thickness(0, 0, 4, 4);
                pills.Children.Add(groupPill);
            }
            panel.Children.Add(pills);
        }
        else if (groups.Count == 1 && latest.LimitName is { Length: > 0 } singleGroup)
        {
            panel.Children.Add(Spaced(Theme.Label(singleGroup, 10.5, Theme.Secondary), 2, 0));
        }

        // The Mac's headline (v1.0.135): when the limit arrives first, the run-out time; otherwise what is left at reset.
        var runOutAt = Forecast.RunOutAt(window);
        var lead = new DockPanel { Margin = new Thickness(0, 12, 0, 0) };
        var pill = DashboardWindow.Pill(forecast.Status, empty: false);
        pill.VerticalAlignment = VerticalAlignment.Center;
        DockPanel.SetDock(pill, Dock.Right);
        lead.Children.Add(pill);
        var (headline, tone, caption) = (runOutAt, forecast.ProjectedUsed) switch
        {
            ({ } at, _) => (DashboardWindow.Clock(at), Theme.Risky, $"Estimated run-out · {Forecast.Span(latest.ResetAt - at)} before reset"),
            (null, > 100) => ("Limit likely before reset", Theme.Risky, (string?)null),
            (null, { } end) => ($"{settings.Meter(end):0}% {settings.Noun} at reset", forecast.Status == PaceStatus.Safe ? Theme.Text : DashboardWindow.StatusBrush(forecast.Status), "Estimated"),
            _ => ($"{settings.Meter(latest.UsedPercent):0}% {settings.Noun} now", Theme.Text, null),
        };
        var words = new StackPanel();
        words.Children.Add(Theme.Number(headline, 19, tone, bold: true));
        if (caption is not null) { words.Children.Add(Theme.Label(caption, 10.5, Theme.Secondary)); }
        lead.Children.Add(words);
        panel.Children.Add(lead);

        var facts = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 8, 0, 0) };
        if (forecast.ProjectedUsed is not null) { facts.Children.Add(Theme.Number($"{settings.Meter(latest.UsedPercent):0}% {settings.Noun} now  ·  ", 10.5, Theme.Secondary)); }
        var resets = Theme.Number(latest.ResetAt <= now ? "Reset due" : $"Resets {DashboardWindow.Clock(latest.ResetAt)}", 10.5, Theme.Secondary);
        resets.ToolTip = $"in {Forecast.Span(latest.ResetAt - now)}";
        facts.Children.Add(resets);
        panel.Children.Add(facts);

        var series = Series(window, snapshots);
        var context = new DockPanel { Margin = new Thickness(0, 6, 0, 10) };
        if (Pace(latest, now) is { } pace)
        {
            var even = Theme.Label(pace.Verdict switch { PaceVerdict.Over => "Above even pace", PaceVerdict.Under => "Below even pace", _ => "At even pace" }, 9.5,
                pace.Verdict switch { PaceVerdict.Over => Theme.Watch, PaceVerdict.Under => Theme.Safe, _ => Theme.Accent });
            even.ToolTip = $"{pace.Points:+0;-0;0} points against an even spread over the window";
            DockPanel.SetDock(even, Dock.Right);
            context.Children.Add(even);
        }
        var confidence = Theme.Label($"Input confidence: {forecast.Confidence}", 9.5, Theme.Tertiary);
        confidence.ToolTip = string.Join(Environment.NewLine, new[] { forecast.Evidence, "Confidence in the available data. This does not measure forecast accuracy." }.OfType<string>());
        context.Children.Add(confidence);
        panel.Children.Add(context);

        panel.Children.Add(new RangeChart(series, window, runOutAt, DashboardWindow.ProviderBrush(provider).Color));
        return Theme.CardOf(panel);
    }

    private static string LongName(double mins) => mins < 1_440 ? $"{Math.Round(mins / 60):0}-hour range" : $"{Math.Round(mins / 1_440):0}-day range";

    /// <summary>The Mac's input confidence: low under five readings, high from 24, and never high on a multi-day
    /// window judged on less than a day of history.</summary>
    private static T Spaced<T>(T element, double top, double left) where T : FrameworkElement { element.Margin = new Thickness(left, top, 0, 0); return element; }
}

/// <summary>The Mac's range chart: the actual line over a soft area, the dotted forecast to reset, an even-pace
/// guide on multi-day windows, the 100% rule, reset and run-out markers, and a readout under the pointer.</summary>
internal sealed class RangeChart : FrameworkElement
{
    private readonly List<(DateTimeOffset At, double Used)> actual;
    private readonly List<(DateTimeOffset At, double Used)> projected = [];
    private readonly List<(DateTimeOffset At, double Used)> ideal = [];
    private readonly DateTimeOffset reset;
    private readonly DateTimeOffset? runOut;
    private readonly Media.Color colour;
    private readonly List<(DateTimeOffset At, double Used)> drawn = [];
    private double? pointer;

    /// <summary>The forecast's usage at a moment between the last reading and the reset.</summary>
    private double UsedAt(DateTimeOffset at)
    {
        var ((from, used), (to, end)) = (projected[0], projected[1]);
        return to <= from ? end : used + (end - used) * Math.Clamp((at - from) / (to - from), 0, 1);
    }

    private DateTimeOffset TimeWhen(double used)
    {
        var ((from, start), (to, end)) = (projected[0], projected[1]);
        return end <= start ? to : from + (to - from) * Math.Clamp((used - start) / (end - start), 0, 1);
    }

    internal RangeChart(List<Snapshot> series, QuotaWindow window, DateTimeOffset? runOutAt, Media.Color line)
    {
        Height = 150;
        actual = series.Select(s => (s.Timestamp, s.UsedPercent)).ToList();
        reset = window.Latest.ResetAt;
        runOut = runOutAt;
        // The provider's colour, matching its bars; the run-out marker keeps the warning colour.
        colour = line;
        if (window.Forecast.ProjectedUsed is { } end && actual.Count > 0)
        {
            projected = [actual[^1], (reset, end)];
            // The chart tops out at 110%. A forecast beyond it is drawn to where it leaves the top, at its true slope,
            // so the dotted line crosses 100% exactly at the run-out marker rather than being flattened into the reset.
            drawn = end <= 110 ? projected : [actual[^1], (TimeWhen(110), 110)];
        }
        if (window.Latest.WindowDurationMins >= 1_440) { ideal = [(reset.AddMinutes(-window.Latest.WindowDurationMins), 0), (reset, 100)]; }
        System.Windows.Automation.AutomationProperties.SetName(this, "Usage so far and forecast to reset");
        MouseMove += (_, e) => { pointer = e.GetPosition(this).X; InvalidateVisual(); };
        MouseLeave += (_, _) => { pointer = null; InvalidateVisual(); };
    }

    protected override void OnRender(Media.DrawingContext dc)
    {
        const double rightPad = 30, bottomPad = 16, topPad = 14;
        var size = RenderSize;
        // Painted so the whole plot takes the pointer, not just the lines.
        dc.DrawRectangle(Media.Brushes.Transparent, null, new Rect(size));
        var plot = new Rect(0, topPad, Math.Max(1, size.Width - rightPad), Math.Max(1, size.Height - topPad - bottomPad));
        var dates = actual.Concat(projected).Concat(ideal).Select(p => p.At).ToList();
        if (dates.Count == 0 || dates.Max() <= dates.Min())
        {
            dc.DrawText(Text("Not enough readings to draw yet.", 10.5, Theme.Tertiary), new Point(0, topPad));
            return;
        }
        var start = dates.Min();
        var span = (dates.Max() - start).TotalSeconds;
        double X(DateTimeOffset at) => plot.Left + plot.Width * (at - start).TotalSeconds / span;
        double Y(double used) => plot.Bottom - plot.Height * Math.Clamp(used, 0, 110) / 110;
        Media.StreamGeometry Line(List<(DateTimeOffset At, double Used)> points, bool closed = false)
        {
            var geometry = new Media.StreamGeometry();
            using (var context = geometry.Open())
            {
                context.BeginFigure(new Point(X(points[0].At), Y(points[0].Used)), closed, closed);
                foreach (var point in points.Skip(1)) { context.LineTo(new Point(X(point.At), Y(point.Used)), true, true); }
                if (closed)
                {
                    context.LineTo(new Point(X(points[^1].At), plot.Bottom), true, false);
                    context.LineTo(new Point(X(points[0].At), plot.Bottom), true, false);
                }
            }
            geometry.Freeze();
            return geometry;
        }

        foreach (var level in new[] { 0.0, 50, 100 })
        {
            var rule = new Media.Pen(Theme.Divider, level == 100 ? 1 : 0.5);
            if (level == 100) { rule.DashStyle = new Media.DashStyle([3, 3], 0); }
            dc.DrawLine(rule, new Point(plot.Left, Y(level)), new Point(plot.Right, Y(level)));
            var label = Text($"{level:0}%", 8.5, Theme.Tertiary);
            dc.DrawText(label, new Point(plot.Right + 4, Y(level) - label.Height / 2));
        }

        if (actual.Count >= 2)
        {
            var area = new Media.LinearGradientBrush(Media.Color.FromArgb(56, colour.R, colour.G, colour.B), Media.Color.FromArgb(3, colour.R, colour.G, colour.B), 90);
            dc.DrawGeometry(area, null, Line(actual, closed: true));
        }
        if (ideal.Count > 0)
        {
            dc.DrawGeometry(null, new Media.Pen(Theme.Fade(Theme.Accent, 0.5), 1) { DashStyle = new Media.DashStyle([1, 3], 0) }, Line(ideal));
        }
        var ink = new Media.SolidColorBrush(colour);
        if (projected.Count > 0)
        {
            // Dotted: where usage is heading, against the solid line of what has been used.
            dc.DrawGeometry(null, new Media.Pen(new Media.SolidColorBrush(Media.Color.FromArgb(230, colour.R, colour.G, colour.B)), 2.2)
            { DashStyle = new Media.DashStyle([0.01, 1.8], 0), DashCap = Media.PenLineCap.Round }, Line(drawn));
        }
        if (actual.Count >= 2)
        {
            dc.DrawGeometry(null, new Media.Pen(ink, 2.2) { LineJoin = Media.PenLineJoin.Round, StartLineCap = Media.PenLineCap.Round, EndLineCap = Media.PenLineCap.Round }, Line(actual));
        }
        else if (actual.Count == 1)
        {
            dc.DrawEllipse(ink, null, new Point(X(actual[0].At), Y(actual[0].Used)), 3, 3);
        }

        if (runOut is { } outAt && outAt >= start && X(outAt) <= plot.Right)
        {
            var x = X(outAt);
            dc.DrawLine(new Media.Pen(Theme.Fade(Theme.Risky, 0.7), 1) { DashStyle = new Media.DashStyle([2, 2], 0) }, new Point(x, Y(100)), new Point(x, plot.Bottom));
            dc.DrawEllipse(Theme.Risky, null, new Point(x, Y(100)), 3, 3);
            var label = Text($"out {Stamp(outAt)} · {Forecast.Span(reset - outAt)} early", 8.5, Theme.Risky, bold: true);
            var left = x > plot.Left + plot.Width / 2 ? x - 5 - label.Width : x + 5;
            Badge(dc, label, left, plot.Top - 2 - label.Height);
        }

        if (X(reset) is var resetX && resetX >= plot.Left && resetX <= plot.Right + 0.5)
        {
            dc.DrawLine(new Media.Pen(Theme.Tertiary, 1) { DashStyle = new Media.DashStyle([2, 3], 0) }, new Point(resetX, plot.Top), new Point(resetX, plot.Bottom));
            var label = Text("reset", 8.5, Theme.Tertiary, bold: true);
            dc.DrawText(label, new Point(resetX - 2 - label.Width, plot.Top - 3 - label.Height));
        }

        var multiDay = span > 86_400;
        foreach (var fraction in new[] { 0.0, 0.5, 1.0 })
        {
            var label = Text(Stamp(start.AddSeconds(span * fraction), multiDay), 8.5, Theme.Tertiary);
            var x = plot.Left + plot.Width * fraction - label.Width * fraction;
            dc.DrawText(label, new Point(x, plot.Bottom + 4));
        }

        if (pointer is { } px && px >= plot.Left - 8 && px <= plot.Right + 8 && actual.Count > 0) { Readout(dc, plot, px, start, span, X, Y); }
    }

    /// <summary>Under the pointer: the nearest reading over the used part of the window, and beyond it a point that
    /// slides along the forecast, saying what is expected to be left by then and how that compares with even pace.</summary>
    private void Readout(Media.DrawingContext dc, Rect plot, double px, DateTimeOffset start, double span, Func<DateTimeOffset, double> X, Func<double, double> Y)
    {
        var settings = AppSettings.Current;
        string Amount(double used) => $"{settings.Meter(Math.Clamp(used, 0, 100)):0}% {settings.Noun}";
        var last = actual[^1];
        var ink = new Media.SolidColorBrush(colour);
        var rows = new List<(Media.Brush? Key, string Label, string Value, Media.Brush Tone)>();
        string title;
        DateTimeOffset at;
        double used;
        if (projected.Count == 0 || px <= X(last.At))
        {
            (at, used) = actual.MinBy(p => Math.Abs(X(p.At) - px));
            title = Stamp(at);
            rows.Add((ink, "Reading", Amount(used), Theme.Text));
        }
        else
        {
            at = start.AddSeconds(span * Math.Clamp((px - plot.Left) / plot.Width, 0, 1));
            if (at > reset) { at = reset; }
            used = UsedAt(at);
            title = $"{Stamp(at)} · in {Forecast.Span(at - DateTimeOffset.UtcNow)}";
            // Past the limit the useful fact is when it was hit; before it, how far the reading moves from today's.
            var change = settings.Meter(Math.Min(used, 100)) - settings.Meter(last.Used);
            rows.Add(used >= 100
                ? (ink, "Forecast", runOut is { } outAt ? $"limit hit {Stamp(outAt)}" : "limit reached", Theme.Risky)
                : (ink, "Forecast", $"approx {Amount(used)} ({change:+0;-0;0})", Theme.Text));
        }
        double? even = ideal.Count > 0 ? 100 * Math.Clamp((at - ideal[0].At) / (ideal[1].At - ideal[0].At), 0, 1) : null;
        if (even is { } level) { rows.Add((Theme.Fade(Theme.Accent, 0.8), "Even pace", Amount(level), Theme.Secondary)); }

        var (x, y) = (X(at), Y(Math.Min(used, 110)));
        dc.DrawLine(new Media.Pen(Theme.Fade(Theme.Tertiary, 0.55), 0.75), new Point(x, plot.Top), new Point(x, plot.Bottom));
        if (even is { } pace) { dc.DrawEllipse(Theme.Accent, null, new Point(x, Y(pace)), 2.5, 2.5); }
        // A filled dot for a reading, a ring for a forecast: measured against expected.
        var forecasting = rows[0].Label == "Forecast";
        dc.DrawEllipse(forecasting ? new Media.SolidColorBrush(Media.Color.FromArgb(255, 30, 30, 34)) : ink, new Media.Pen(forecasting ? ink : Theme.Fade(Theme.Text, 0.9), forecasting ? 2 : 1), new Point(x, y), 4, 4);

        // The card: title, then a row per line with its colour key, sat in the half of the plot the line is not in.
        const double pad = 7, gap = 3, key = 10, column = 62;
        var heading = Text(title, 9.5, Theme.Text, bold: true);
        var texts = rows.Select(r => (r.Key, Label: Text(r.Label, 9, Theme.Tertiary), Value: Text(r.Value, 9.5, r.Tone, bold: r.Label == "Forecast" || r.Label == "Reading"))).ToList();
        var width = Math.Max(heading.Width, texts.Max(t => key + column + t.Value.Width)) + pad * 2;
        var height = pad * 2 + heading.Height + texts.Sum(t => t.Value.Height + gap);
        var left = x + 10 + width <= plot.Right ? x + 10 : x - 10 - width;
        left = Math.Max(plot.Left, left);
        var top = y < plot.Top + plot.Height / 2 ? plot.Bottom - height : plot.Top;
        dc.DrawRoundedRectangle(new Media.SolidColorBrush(Media.Color.FromArgb(214, 18, 19, 23)), new Media.Pen(new Media.SolidColorBrush(Media.Color.FromArgb(40, 255, 255, 255)), 1),
            new Rect(left, top, width, height), 7, 7);
        dc.DrawText(heading, new Point(left + pad, top + pad));
        var rowTop = top + pad + heading.Height + gap;
        foreach (var (swatch, label, value) in texts)
        {
            if (swatch is not null) { dc.DrawEllipse(swatch, null, new Point(left + pad + 3, rowTop + value.Height / 2), 3, 3); }
            dc.DrawText(label, new Point(left + pad + key, rowTop + (value.Height - label.Height) / 2));
            dc.DrawText(value, new Point(left + pad + key + column, rowTop));
            rowTop += value.Height + gap;
        }
    }

    private static void Badge(Media.DrawingContext dc, Media.FormattedText label, double left, double top)
    {
        const double pad = 4;
        dc.DrawRoundedRectangle(new Media.SolidColorBrush(Media.Color.FromArgb(158, 0, 0, 0)), null, new Rect(left - pad, top - pad / 2, label.Width + pad * 2, label.Height + pad), 4, 4);
        dc.DrawText(label, new Point(left, top));
    }

    private static string Stamp(DateTimeOffset at, bool withDay = true) =>
        at.ToLocalTime().ToString(withDay ? "ddd HH:mm" : "HH:mm", CultureInfo.InvariantCulture);

    private Media.FormattedText Text(string text, double size, Media.Brush brush, bool bold = false) =>
        new(text, CultureInfo.CurrentUICulture, System.Windows.FlowDirection.LeftToRight,
            new Media.Typeface(new Media.FontFamily("Segoe UI Variable Text, Segoe UI"), FontStyles.Normal, bold ? FontWeights.SemiBold : FontWeights.Normal, FontStretches.Normal),
            size, brush, Media.VisualTreeHelper.GetDpi(this).PixelsPerDip);
}
