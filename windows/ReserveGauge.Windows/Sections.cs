using System.Globalization;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using Media = System.Windows.Media;

namespace ReserveGauge.Windows;

/// <summary>Claude's pre-paid overage, as its usage endpoint reports it. Amounts arrive in the currency's minor units.</summary>
internal sealed record ExtraUsage(bool Enabled, double Used, double? Limit, string Currency)
{
    /// <summary>Null unless the reply carries a real ISO currency and a spend; missing spend is unknown, not zero.</summary>
    internal static ExtraUsage? Parse(JsonElement root)
    {
        if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("extra_usage", out var extra) || extra.ValueKind != JsonValueKind.Object
            || !extra.TryGetProperty("currency", out var code) || code.ValueKind != JsonValueKind.String) { return null; }
        var currency = code.GetString()!.ToUpperInvariant();
        if (currency is "XXX" or "XTS" || Culture(currency) is not { } culture) { return null; }
        var divisor = Math.Pow(10, culture.NumberFormat.CurrencyDecimalDigits);
        double? Amount(string key) => extra.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.Number
            && value.TryGetDouble(out var number) && double.IsFinite(number) && number >= 0 ? number / divisor : null;
        if (Amount("used_credits") is not { } used) { return null; }
        var enabled = extra.TryGetProperty("is_enabled", out var on) && on.ValueKind == JsonValueKind.True;
        return new ExtraUsage(enabled, used, Amount("monthly_limit"), currency);
    }

    internal string Format(double amount)
    {
        var culture = Culture(Currency)!;
        var format = (NumberFormatInfo)CultureInfo.GetCultureInfo("en-GB").NumberFormat.Clone();
        format.CurrencySymbol = Currency == "GBP" ? "£" : culture.NumberFormat.CurrencySymbol;
        format.CurrencyDecimalDigits = culture.NumberFormat.CurrencyDecimalDigits;
        return amount.ToString("C", format);
    }

    private static CultureInfo? Culture(string currency) => CultureInfo.GetCultures(CultureTypes.SpecificCultures)
        .FirstOrDefault(c => { try { return new RegionInfo(c.Name).ISOCurrencySymbol == currency; } catch (ArgumentException) { return false; } });
}

/// <summary>One line of advice, as the Mac's RecommendationEngine words it.</summary>
internal sealed record Advice(PaceStatus Status, string Provider, string Message, string? Action);

/// <summary>The Mac's recommendations (v1.0.135): per provider from its long and five-hour forecasts, plus a
/// cross-provider hint when one is in trouble and another has clear headroom. Worst first.</summary>
internal static class Recommendations
{
    internal static List<Advice> For(IReadOnlyList<(ProviderInfo Provider, IReadOnlyList<QuotaWindow> Windows)> cards, DateTimeOffset now)
    {
        var items = new List<Advice>();
        var sessions = new List<(string Key, string Name, QuotaWindow Window)>();
        foreach (var (provider, windows) in cards)
        {
            var groupCount = windows.Where(w => w.Latest.LimitId is not null).Select(w => w.Latest.LimitId).Distinct().Count();
            // With several Antigravity model groups, the advice names the group it is about.
            string NameFor(QuotaWindow window) => (groupCount > 1 || window.Latest.IsPartnerGroup) && window.Latest.LimitName is { Length: > 0 }
                ? $"{provider.Name} ({AntigravityGroup.ShortName(window.Latest.LimitName, window.Latest.LimitId)})" : provider.Name;
            var shorts = windows.Where(w => w.Latest.WindowDurationMins < 1_440).ToList();
            var longs = windows.Where(w => w.Latest.WindowDurationMins >= 1_440).ToList();
            var session = shorts.Any(w => w.Latest.LimitId is not null) ? MostUrgent(shorts) : shorts.FirstOrDefault();
            var longest = longs.Any(w => w.Latest.LimitId is not null) ? MostUrgent(longs) : longs.LastOrDefault();
            if (longest is { } week)
            {
                var name = NameFor(week);
                var period = week.Latest.WindowDurationMins >= 28 * 1_440 ? "monthly" : "weekly";
                var left = week.Forecast.ProjectedUsed is { } used ? $"{Math.Max(0, 100 - used):0}%" : null;
                switch (week.Forecast.Status)
                {
                    case PaceStatus.Limited:
                        items.Add(new(PaceStatus.Limited, name, $"{name} {period} limit reached. Resets {DashboardWindow.Clock(week.Latest.ResetAt)}.", null));
                        break;
                    case PaceStatus.Safe when left is not null:
                        items.Add(new(PaceStatus.Safe, name, $"{name} is on track: about {left} of your {period} left at reset (est.).", null));
                        break;
                    case PaceStatus.Watch when left is not null:
                        items.Add(new(PaceStatus.Watch, name, $"{name} {period} is getting tight, ~{left} left at reset. Ease off for routine work.", "Use lower effort for routine work."));
                        break;
                    case PaceStatus.Risky or PaceStatus.LimitLikely:
                        items.Add(new(PaceStatus.Risky, name, $"{name} {period} will run out before reset at this pace. Lower effort or slow down.", "Lower effort or slow down to reach reset."));
                        break;
                }
            }
            if (session is { } five)
            {
                var name = NameFor(five);
                sessions.Add((provider.Key, provider.Name, five));
                var message = five.Forecast.Status switch
                {
                    PaceStatus.Watch => $"{name} is near its 5h cap. Lower effort for routine edits.",
                    PaceStatus.Risky => $"{name} 5h is risky. Lower effort or switch provider for routine edits.",
                    PaceStatus.LimitLikely => $"{name} may hit the 5h limit in ~{Forecast.Span(TimeSpan.FromHours(five.Forecast.HoursToLimit ?? 0))}. Save it for complex work.",
                    PaceStatus.Limited => $"{name} hit the 5h limit. Resets {DashboardWindow.Clock(five.Latest.ResetAt)}.",
                    _ => null,
                };
                if (message is not null) { items.Add(new(five.Forecast.Status, name, message, null)); }
            }
        }
        if (sessions.Count >= 2 && sessions.Any(s => s.Window.Forecast.Status >= PaceStatus.Risky))
        {
            var best = sessions.MaxBy(s => s.Window.Latest.RemainingPercent);
            var trouble = sessions.Where(s => s.Window.Forecast.Status >= PaceStatus.Risky).MaxBy(s => s.Window.Forecast.Status);
            if (best.Key != trouble.Key && best.Window.Latest.RemainingPercent - trouble.Window.Latest.RemainingPercent > 15)
            {
                items.Add(new(PaceStatus.Safe, best.Name, $"{best.Name} has more headroom right now. Consider it for routine edits.", null));
            }
        }
        // Stable: equal severities keep provider order.
        return items.Select((item, index) => (item, index)).OrderByDescending(x => x.item.Status).ThenBy(x => x.index).Select(x => x.item).ToList();
    }

    /// <summary>The window most in need of attention, ranked as the forecast card's auto focus ranks them.</summary>
    private static QuotaWindow? MostUrgent(IEnumerable<QuotaWindow> windows) => windows
        .OrderByDescending(w => w.Forecast.Status == PaceStatus.Limited)
        .ThenBy(w => Forecast.RunOutAt(w) ?? DateTimeOffset.MaxValue)
        .ThenByDescending(w => w.Forecast.ProjectedUsed ?? -1)
        .ThenByDescending(w => w.Latest.UsedPercent)
        .FirstOrDefault();

    /// <summary>Advice sharing a status and an action merges into one line naming every provider it applies to.</summary>
    internal static List<(string Title, string Body)> Grouped(IEnumerable<Advice> advice) =>
        advice.GroupBy(a => a.Action is null ? (a.Status, a.Message) : (a.Status, a.Action))
            .Select(group => group.First().Action is { } action
                ? (Join(group.Select(a => a.Provider).Distinct().ToList()), action)
                : ("", group.First().Message))
            .Take(3).ToList();

    private static string Join(List<string> names) => names.Count switch
    {
        1 => names[0],
        2 => $"{names[0]} and {names[1]}",
        _ => $"{string.Join(", ", names[..^1])} and {names[^1]}",
    };
}

/// <summary>The cards below the forecast, laid out as the Mac's dashboard sections.</summary>
internal static class Sections
{
    internal static Border? RecommendationCard(IReadOnlyList<(ProviderInfo Provider, IReadOnlyList<QuotaWindow> Windows)> cards)
    {
        var groups = Recommendations.Grouped(Recommendations.For(cards, DateTimeOffset.UtcNow));
        if (groups.Count == 0) { return null; }
        var panel = new StackPanel();
        foreach (var (title, body) in groups)
        {
            var item = new StackPanel { Margin = new Thickness(0, panel.Children.Count == 0 ? 0 : 9, 0, 0) };
            if (title.Length > 0) { item.Children.Add(Theme.Label(title, 11, Theme.Text, bold: true)); }
            item.Children.Add(Theme.Label(body, 11, Theme.Secondary));
            panel.Children.Add(item);
        }
        return Theme.CardOf(panel);
    }

    /// <summary>Only when the account has overage switched on and has spent some.</summary>
    internal static Border? OverageCard(ExtraUsage? usage)
    {
        if (usage is not { Enabled: true, Used: > 0 } u) { return null; }
        var panel = new StackPanel();
        var fraction = u.Limit is { } cap && cap > 0 ? u.Used / cap : (double?)null;
        var tone = fraction switch { null => Theme.Text, >= 1 => Theme.Limited, >= 0.8 => Theme.Watch, _ => Theme.Safe };
        var top = new DockPanel();
        var spent = Theme.Number($"{u.Format(u.Used)} used", 12, tone, bold: true);
        DockPanel.SetDock(spent, Dock.Right);
        top.Children.Add(spent);
        top.Children.Add(Theme.Label("Claude Code overage", 11, Theme.Secondary, bold: true));
        panel.Children.Add(top);
        if (fraction is { } share && u.Limit is { } limit)
        {
            var bar = new Grid { Height = 9, Margin = new Thickness(0, 8, 0, 6) };
            bar.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(Math.Min(1, share), GridUnitType.Star) });
            bar.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(Math.Max(0, 1 - share), GridUnitType.Star) });
            var track = new Border { Background = Theme.Track, CornerRadius = new CornerRadius(4.5) };
            Grid.SetColumnSpan(track, 2); bar.Children.Add(track);
            bar.Children.Add(new Border { Background = tone, CornerRadius = new CornerRadius(4.5) });
            panel.Children.Add(bar);
            panel.Children.Add(Theme.Label($"{u.Format(u.Used)} of {u.Format(limit)} limit · {Math.Round(share * 100):0}%", 10, Theme.Tertiary));
        }
        else
        {
            panel.Children.Add(Spaced(Theme.Label(u.Currency == "GBP" ? "Extra usage beyond your plan." : $"Extra usage billed in {u.Currency}.", 10, Theme.Tertiary), 6));
        }
        return Theme.CardOf(panel);
    }

    private static T Spaced<T>(T element, double top) where T : FrameworkElement { element.Margin = new Thickness(0, top, 0, 0); return element; }
}
