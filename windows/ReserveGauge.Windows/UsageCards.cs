using System.Windows;
using System.Windows.Controls;
using HorizontalAlignment = System.Windows.HorizontalAlignment;
using Orientation = System.Windows.Controls.Orientation;

namespace ReserveGauge.Windows;

/// <summary>The Mac's Trends and Daily usage cards, read from this PC's Claude Code and Codex logs. Providers with
/// quota but no local logs get a "No local history" row rather than an invented series.</summary>
internal static class UsageCards
{
    private static bool HasLogs(string provider) => provider is "claude" or "codex";

    internal static Border Trends(IReadOnlyList<ProviderInfo> shown, UsageSummary summary)
    {
        var panel = new StackPanel();
        panel.Children.Add(Theme.Label("Trend · this week vs last", 11, Theme.Secondary, bold: true));
        foreach (var provider in shown)
        {
            if (!HasLogs(provider.Key) || !summary.Providers.TryGetValue(provider.Key, out var usage)) { panel.Children.Add(NoHistory(provider)); continue; }
            var row = new DockPanel { Margin = new Thickness(0, 10, 0, 0) };
            var thisWeek = usage.Weeks.Length > 0 ? usage.Weeks[^1] : 0;
            var lastWeek = usage.Weeks.Length > 1 ? usage.Weeks[^2] : 0;
            TextBlock change;
            if (UsageLog.TrendPercent(thisWeek, lastWeek) is { } percent)
            {
                var up = percent >= 0;
                // Heavier usage trending up is a watch signal; easing off is good.
                var tone = Math.Abs(percent) < 5 ? Theme.Tertiary : up ? Theme.Watch : Theme.Safe;
                change = Theme.Number($"{(up ? "↗" : "↘")} {(up ? "+" : "")}{percent}%", 10.5, tone, bold: true);
                change.ToolTip = $"Last week {UsageLog.Tokens(lastWeek)} tokens";
            }
            else { change = Theme.Label("new", 10, Theme.Tertiary); }
            change.VerticalAlignment = VerticalAlignment.Center;
            DockPanel.SetDock(change, Dock.Right);
            row.Children.Add(change);
            var name = Theme.Label(provider.DashboardName, 11, Theme.Text, bold: true);
            name.Width = 86; name.VerticalAlignment = VerticalAlignment.Center;
            DockPanel.SetDock(name, Dock.Left);
            row.Children.Add(name);
            var spark = Sparkline(usage.Weeks);
            DockPanel.SetDock(spark, Dock.Left);
            row.Children.Add(spark);
            var tokens = Theme.Number(UsageLog.Tokens(thisWeek), 11.5, Theme.Secondary);
            tokens.Margin = new Thickness(10, 0, 0, 0); tokens.VerticalAlignment = VerticalAlignment.Center;
            row.Children.Add(tokens);
            panel.Children.Add(row);
        }
        return Theme.CardOf(panel);
    }

    /// <summary>Weekly totals oldest to newest, newest accented.</summary>
    private static FrameworkElement Sparkline(long[] weeks)
    {
        var grid = new Grid { Width = 64, Height = 20 };
        var max = Math.Max(1, weeks.DefaultIfEmpty(0).Max());
        for (var i = 0; i < weeks.Length; i++)
        {
            grid.ColumnDefinitions.Add(new ColumnDefinition());
            var bar = new Border
            {
                Background = i == weeks.Length - 1 ? Theme.Accent : Theme.Brush("38FFFFFF"),
                CornerRadius = new CornerRadius(1.5),
                Height = Math.Max(2, 20.0 * weeks[i] / max),
                VerticalAlignment = VerticalAlignment.Bottom,
                Margin = new Thickness(i == 0 ? 0 : 1.5, 0, i == weeks.Length - 1 ? 0 : 1.5, 0),
            };
            Grid.SetColumn(bar, i);
            grid.Children.Add(bar);
        }
        return grid;
    }

    internal static Border Daily(IReadOnlyList<ProviderInfo> shown, UsageSummary summary)
    {
        var settings = AppSettings.Current;
        var panel = new StackPanel();
        var top = new DockPanel();
        // As the Mac: spend can be switched off, and the demo leaves out the totals.
        if (settings.ShowSpendTracking && !settings.DemoMode)
        {
            var spend = Theme.Number($"Today {Money(summary.TodayCostGbp)} · 30d {Money(summary.Last30DaysCostGbp)}", 11, Theme.Text, bold: true);
            DockPanel.SetDock(spend, Dock.Right);
            top.Children.Add(spend);
        }
        top.Children.Add(Theme.Label("Daily usage", 13, Theme.Text, bold: true));
        panel.Children.Add(top);
        foreach (var provider in shown)
        {
            if (!HasLogs(provider.Key) || !summary.Providers.TryGetValue(provider.Key, out var usage)) { panel.Children.Add(NoHistory(provider)); continue; }
            panel.Children.Add(DailyRow(provider, usage));
        }
        if (summary.PeakWindow is { } peak)
        {
            var line = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 12, 0, 0) };
            line.Children.Add(Theme.Label("◷", 10.5, Theme.Accent));
            var text = Theme.Number($"Most active {peak}", 10.5, Theme.Secondary);
            text.Margin = new Thickness(5, 0, 0, 0);
            line.Children.Add(text);
            panel.Children.Add(line);
        }
        var note = Theme.Label(settings.ShowSpendTracking
            ? "This PC's local logs only. Spend is estimated metered cost; on a flat plan it's the equivalent value you're getting."
            : "This PC's local logs only.", 9, Theme.Tertiary);
        note.TextWrapping = TextWrapping.Wrap;
        note.Margin = new Thickness(0, 12, 0, 0);
        panel.Children.Add(note);
        return Theme.CardOf(panel);
    }

    private static FrameworkElement DailyRow(ProviderInfo provider, ProviderUsage usage)
    {
        var panel = new StackPanel { Margin = new Thickness(0, 12, 0, 0) };
        var top = new DockPanel { Margin = new Thickness(0, 0, 0, 6) };
        var average = Theme.Number(AppSettings.Current.ShowSpendTracking
            ? $"avg {UsageLog.Tokens(usage.AverageDailyTokens)}/day · approx {Money(usage.WeekCostGbp)}/wk"
            : $"avg {UsageLog.Tokens(usage.AverageDailyTokens)}/day", 10, Theme.Secondary);
        DockPanel.SetDock(average, Dock.Right);
        top.Children.Add(average);
        top.Children.Add(Theme.Label(provider.DashboardName, 11, Theme.Secondary, bold: true));
        panel.Children.Add(top);
        var bars = new Grid { Height = 70 };
        var max = Math.Max(1, usage.Last7DaysTokens.DefaultIfEmpty(0).Max());
        for (var i = 0; i < usage.Last7DaysTokens.Length; i++)
        {
            var tokens = usage.Last7DaysTokens[i];
            var day = usage.Last7Days[i];
            bars.ColumnDefinitions.Add(new ColumnDefinition());
            var column = new StackPanel { VerticalAlignment = VerticalAlignment.Bottom, Margin = new Thickness(2.5, 0, 2.5, 0) };
            var value = Theme.Number(tokens > 0 ? UsageLog.Tokens(tokens) : "", 10, Theme.Secondary);
            value.HorizontalAlignment = HorizontalAlignment.Center;
            column.Children.Add(value);
            column.Children.Add(new Border
            {
                Background = i == usage.Last7DaysTokens.Length - 1 ? Theme.Accent : Theme.Fade(Theme.Accent, 0.55),
                CornerRadius = new CornerRadius(3),
                Height = Math.Max(tokens > 0 ? 3 : 1, 36.0 * tokens / max),
                Margin = new Thickness(0, 3, 0, 3),
            });
            var label = Theme.Number(day.Day.ToString("00"), 10, Theme.Secondary);
            label.HorizontalAlignment = HorizontalAlignment.Center;
            column.Children.Add(label);
            column.ToolTip = tokens > 0 ? $"{day:ddd d MMM}: {UsageLog.Tokens(tokens)} tokens" : $"{day:ddd d MMM}: no usage";
            column.Background = System.Windows.Media.Brushes.Transparent;
            Grid.SetColumn(column, i);
            bars.Children.Add(column);
        }
        panel.Children.Add(bars);
        return panel;
    }

    private static string Money(double gbp) => UsageLog.Money(gbp, AppSettings.Current.SpendInGbp);

    private static FrameworkElement NoHistory(ProviderInfo provider)
    {
        var row = new DockPanel { Margin = new Thickness(0, 10, 0, 0) };
        var note = Theme.Label("No local history", 10, Theme.Tertiary);
        DockPanel.SetDock(note, Dock.Right);
        row.Children.Add(note);
        row.Children.Add(Theme.Label(provider.DashboardName, 11, Theme.Secondary, bold: true));
        return row;
    }
}
