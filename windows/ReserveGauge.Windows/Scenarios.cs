using System.IO;
using System.Text;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;

namespace ReserveGauge.Windows;

/// <summary>One what-if: the focused forecast with the rest of the window's burn scaled by a ratio.</summary>
internal sealed record Scenario(string Title, double Ratio, double ProjectedUsed, DateTimeOffset? RunOutAt, string Evidence);

/// <summary>The Mac's what-ifs (ScenarioEngine, default-multiplier path): how the focused window ends at lower or higher
/// effort, and for Codex with Fast Mode switched. Windows has no observed per-effort history yet, so every tile uses
/// the Mac's default burn multipliers and says so.</summary>
internal static class Scenarios
{
    private static readonly (string Tier, double Burn)[] ClaudeEffort = [("low", 0.55), ("medium", 0.75), ("high", 1.00), ("xhigh", 1.30), ("max", 1.60)];
    private static readonly (string Tier, double Burn)[] CodexEffort = [("low", 0.60), ("medium", 0.80), ("high", 1.00), ("xhigh", 1.30)];
    private const double FastBurn = 2.5;

    internal static List<Scenario> For(string provider, QuotaWindow window, string? effort, bool fast, DateTimeOffset now)
    {
        if (provider is not ("codex" or "claude") || window.Forecast.Status is PaceStatus.Limited or PaceStatus.NoData
            || window.Forecast.ProjectedUsed is not { } end) { return []; }
        var latest = window.Latest;
        var future = end - latest.UsedPercent;
        if (future <= 0.1) { return []; }
        var tiers = provider == "claude" ? ClaudeEffort : CodexEffort;
        var assumed = effort is null || Array.FindIndex(tiers, t => t.Tier == effort) < 0;
        var current = assumed ? Array.FindIndex(tiers, t => t.Tier == "high") : Array.FindIndex(tiers, t => t.Tier == effort);
        var hours = (latest.ResetAt - latest.Timestamp).TotalHours;

        Scenario Make(string title, double ratio, string evidence)
        {
            var projected = latest.UsedPercent + future * ratio;
            // The scaled burn is linear, so the limit arrives where the scaled line crosses 100%.
            DateTimeOffset? runOut = projected > 100 && hours > 0 ? latest.Timestamp.AddHours(hours * (100 - latest.UsedPercent) / (future * ratio)) : null;
            return new Scenario(title, ratio, projected, runOut is { } at && at < latest.ResetAt ? at : null, evidence);
        }
        string Effort(int index)
        {
            var ratio = tiers[index].Burn / tiers[current].Burn;
            return $"Default · {ratio:0.##}× burn{(assumed ? "\nAssumes high effort" : "")}";
        }
        var list = new List<Scenario>();
        if (current > 0) { list.Add(Make(Title(tiers[current - 1].Tier), tiers[current - 1].Burn / tiers[current].Burn, Effort(current - 1))); }
        if (current < tiers.Length - 1) { list.Add(Make(Title(tiers[current + 1].Tier), tiers[current + 1].Burn / tiers[current].Burn, Effort(current + 1))); }
        if (provider == "codex")
        {
            list.Add(fast
                ? Make("Fast Mode off", 1 / FastBurn, "Default speed estimate")
                : Make("Fast Mode on", FastBurn, "Default speed estimate\nAssumes standard speed"));
        }
        if (current < tiers.Length - 2) { list.Add(Make(Title(tiers[^1].Tier), tiers[^1].Burn / tiers[current].Burn, Effort(tiers.Length - 1))); }
        return list;
    }

    private static string Title(string tier) => tier switch { "xhigh" => "Extra-high effort", "max" => "Max effort", _ => char.ToUpperInvariant(tier[0]) + tier[1..] + " effort" };

    /// <summary>The effort and Fast Mode of the most recent session, read from the tail of its newest transcript.
    /// Null effort means unknown, and the tiles then assume high, as the Mac does.</summary>
    internal static (string? Effort, bool Fast) CurrentSettings(string provider)
    {
        var (root, prefix) = provider == "codex" ? (AgentScan.CodexRoot, "rollout-") : (AgentScan.ClaudeRoot, "");
        try
        {
            if (!Directory.Exists(root)) { return (null, false); }
            var newest = new DirectoryInfo(root).EnumerateFiles(prefix + "*.jsonl", new EnumerationOptions { RecurseSubdirectories = true, IgnoreInaccessible = true })
                .MaxBy(file => file.LastWriteTimeUtc);
            if (newest is null) { return (null, false); }
            string? effort = null;
            var fast = false;
            foreach (var line in Tail(newest.FullName).Reverse())
            {
                if (effort is not null) { break; }
                try
                {
                    using var document = JsonDocument.Parse(line);
                    var root2 = document.RootElement;
                    if (provider == "codex")
                    {
                        if (root2.TryGetProperty("type", out var type) && type.ValueEquals("turn_context") && root2.TryGetProperty("payload", out var payload))
                        {
                            effort = Text(payload, "effort") ?? Text(payload, "reasoning_effort") ?? "";
                            fast = Text(payload, "service_tier") is { } tier && tier.Contains("fast", StringComparison.OrdinalIgnoreCase);
                        }
                    }
                    else if (root2.TryGetProperty("message", out var message) && message.ValueKind == JsonValueKind.Object && Text(message, "role") == "assistant")
                    {
                        effort = Text(root2, "perTurnEffort") ?? Text(root2, "effort")
                            ?? (message.TryGetProperty("output_config", out var output) ? Text(output, "effort") : null) ?? "";
                    }
                }
                catch (JsonException) { }
            }
            return (string.IsNullOrEmpty(effort) ? null : effort.ToLowerInvariant(), fast);
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { return (null, false); }

        static string? Text(JsonElement element, string name) =>
            element.ValueKind == JsonValueKind.Object && element.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;
    }

    /// <summary>Complete lines from the last 256 KB, read while the agent may still be writing the file.</summary>
    private static string[] Tail(string path)
    {
        using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        var start = Math.Max(0, stream.Length - 256 * 1024);
        stream.Position = start;
        var buffer = new byte[stream.Length - start];
        stream.ReadExactly(buffer);
        var lines = Encoding.UTF8.GetString(buffer).Split('\n', StringSplitOptions.RemoveEmptyEntries);
        // The first line is partial unless the read began at the start of the file.
        return start > 0 && lines.Length > 0 ? lines[1..] : lines;
    }

    /// <summary>The Mac's what-if grid: a header naming the window and where the current pace lands, then two tiles a row.</summary>
    internal static FrameworkElement? Card(string provider, QuotaWindow window)
    {
        // Demo mode uses the demo's medium effort rather than reading this PC's transcripts.
        var (effort, fast) = AppSettings.Current.DemoMode ? ("medium", false) : CurrentSettings(provider);
        var scenarios = For(provider, window, effort, fast, DateTimeOffset.UtcNow);
        if (scenarios.Count == 0) { return null; }
        var settings = AppSettings.Current;
        var latest = window.Latest;
        var panel = new StackPanel { Margin = new Thickness(0, 0, 0, 12) };
        var header = new DockPanel { Margin = new Thickness(2, 0, 2, 6) };
        var pace = Forecast.RunOutAt(window) is { } out_
            ? $"Current pace: {Forecast.Span(latest.ResetAt - out_)} early"
            : window.Forecast.ProjectedUsed < 100 ? "Current pace reaches reset" : "";
        var right = Theme.Number(pace, 10.5, Theme.Secondary);
        DockPanel.SetDock(right, Dock.Right);
        header.Children.Add(right);
        var scope = latest.WindowDurationMins >= 28 * 1_440 ? "this month" : latest.WindowDurationMins >= 1_440 ? "this week" : latest.WindowLabel;
        header.Children.Add(Theme.Label($"What-ifs · {scope}", 11, Theme.Secondary, bold: true));
        panel.Children.Add(header);
        var grid = new UniformGrid { Columns = 2 };
        foreach (var scenario in scenarios)
        {
            var tile = new StackPanel();
            tile.Children.Add(Theme.Label(scenario.Title, 11, Theme.Text, bold: true));
            if (scenario.RunOutAt is { } at)
            {
                tile.Children.Add(Gap(Theme.Number($"{Forecast.Span(latest.ResetAt - at)} early", 13, Theme.Risky, bold: true)));
            }
            else
            {
                var (label, tone) = scenario.ProjectedUsed switch
                {
                    < 99.5 => ("Within limit", Theme.Safe),
                    <= 100.5 => ("At limit at reset", Theme.Watch),
                    _ => ("Over limit by reset", Theme.Risky),
                };
                tile.Children.Add(Gap(Theme.Label(label, 13, tone, bold: true)));
                var change = (window.Forecast.ProjectedUsed!.Value - scenario.ProjectedUsed) * (settings.ShowRemaining ? 1 : -1);
                var detail = scenario.ProjectedUsed <= 100 ? $"{settings.Meter(scenario.ProjectedUsed):0}% {settings.Noun} at reset" : "";
                if (Math.Abs(change) >= 0.5)
                {
                    var words = settings.ShowRemaining ? (change > 0 ? "more left" : "less left") : (change > 0 ? "less used" : "more used");
                    detail = string.Join(" · ", new[] { detail, $"{Math.Abs(change):0.#} pts {words}" }.Where(part => part.Length > 0));
                }
                if (detail.Length > 0) { tile.Children.Add(Gap(Theme.Label(detail, 9, Theme.Secondary))); }
            }
            tile.Children.Add(Gap(Theme.Label(scenario.Evidence, 9, Theme.Secondary)));
            var card = Theme.CardOf(tile);
            card.Padding = new Thickness(10);
            card.CornerRadius = new CornerRadius(10);
            card.Margin = grid.Children.Count % 2 == 0 ? new Thickness(0, 0, 4, 8) : new Thickness(4, 0, 0, 8);
            grid.Children.Add(card);
        }
        panel.Children.Add(grid);
        return panel;
    }

    private static T Gap<T>(T element) where T : FrameworkElement { element.Margin = new Thickness(0, 4, 0, 0); return element; }
}
