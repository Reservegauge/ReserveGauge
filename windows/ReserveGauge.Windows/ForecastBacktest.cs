using System.Globalization;
using System.Text;

namespace ReserveGauge.Windows;

/// <summary>Scores forecast methods against quota windows that have closed, as the Mac's ForecastBacktest does:
/// at 72, 24 and 6 hours before each reset, each method forecasts from only the readings known then, and its
/// projection is compared with the highest use actually reached. Unlike the Mac's, the Smart score here is the full
/// forecast the dashboard shows (usual pattern and recent daily pace included), fed every earlier reading of that
/// provider and window, so it measures what the user actually saw.</summary>
internal static class ForecastBacktest
{
    internal sealed record Score(string Provider, string Window, string Method, int Checkpoints, int Windows, double MeanAbsoluteError, double MedianAbsoluteError, double Bias);

    internal sealed record Report(int Readings, DateTimeOffset? Earliest, DateTimeOffset? Latest, int CompletedWindows, IReadOnlyList<Score> Scores);

    private static readonly TimeSpan[] CheckpointsBeforeReset = [TimeSpan.FromHours(72), TimeSpan.FromHours(24), TimeSpan.FromHours(6)];

    /// <summary>The Mac's raw bases, kept to its formula so the two backtests compare like with like.</summary>
    private static readonly (string Name, double? LookbackHours)[] RawMethods = [("last 1h", 1), ("last 3h", 3), ("last 6h", 6), ("last 24h", 24), ("since window opened", null)];

    internal static Report Evaluate(IReadOnlyList<Snapshot> snapshots, DateTimeOffset now)
    {
        var sorted = snapshots.Where(s => s.Timestamp <= now && double.IsFinite(s.UsedPercent)).OrderBy(s => s.Timestamp).ToList();
        var errors = new Dictionary<(string, double, string), List<double>>();
        var windows = new Dictionary<(string, double, string), HashSet<DateTimeOffset>>();
        var completed = 0;
        // Each Antigravity model group is scored on its own history, under its own name.
        foreach (var group in sorted.GroupBy(s => (s.Provider, LimitId: s.LimitId ?? "", s.WindowDurationMins)))
        {
            var history = group.ToList();
            var provider = group.Key.LimitId.Length == 0 ? group.Key.Provider
                : $"{group.Key.Provider} ({history.LastOrDefault(s => s.LimitName is not null)?.LimitName ?? group.Key.LimitId})";
            foreach (var series in Split(history).Where(series => series[^1].ResetAt <= now))
            {
                completed++;
                var reset = series[^1].ResetAt;
                var observed = series.Where(s => s.Timestamp <= reset).ToList();
                // A closed window is a measured outcome only if it was watched until near its end.
                if (observed.Count == 0 || observed[^1].Timestamp < reset.AddHours(-6)) { continue; }
                var actual = observed.Max(s => s.UsedPercent);
                var used = new HashSet<Snapshot>(ReferenceEqualityComparer.Instance);
                foreach (var before in CheckpointsBeforeReset)
                {
                    var index = observed.FindLastIndex(s => s.Timestamp <= reset - before);
                    if (index < 1 || !used.Add(observed[index])) { continue; }
                    var checkpoint = observed[index];
                    var prefix = observed.Take(index + 1).ToList();
                    var known = history.Where(s => s.Timestamp <= checkpoint.Timestamp).ToList();
                    var projections = RawMethods.Select(m => (m.Name, Projected: Raw(prefix, m.LookbackHours, checkpoint.Timestamp)))
                        .Append(("Smart (as shown)", Forecast.Assess(known, checkpoint.Timestamp).ProjectedUsed));
                    foreach (var (method, projected) in projections)
                    {
                        if (projected is not { } p || !double.IsFinite(p)) { continue; }
                        var key = (provider, group.Key.WindowDurationMins, method);
                        (errors.TryGetValue(key, out var list) ? list : errors[key] = []).Add(actual - Math.Min(100, p));
                        (windows.TryGetValue(key, out var set) ? set : windows[key] = []).Add(reset);
                    }
                }
            }
        }
        var scores = errors.Select(pair =>
        {
            var absolute = pair.Value.Select(Math.Abs).OrderBy(e => e).ToList();
            var middle = absolute.Count / 2;
            var median = absolute.Count % 2 == 0 ? (absolute[middle - 1] + absolute[middle]) / 2 : absolute[middle];
            var (provider, duration, method) = pair.Key;
            var label = duration < 1_440 ? $"{Math.Round(duration / 60):0}h" : $"{Math.Round(duration / 1_440):0}d";
            return new Score(provider, label, method, pair.Value.Count, windows[pair.Key].Count, absolute.Average(), median, pair.Value.Average());
        }).OrderBy(s => s.Provider).ThenBy(s => s.Window).ThenBy(s => s.MeanAbsoluteError).ToList();
        return new Report(sorted.Count, sorted.FirstOrDefault()?.Timestamp, sorted.LastOrDefault()?.Timestamp, completed, scores);
    }

    /// <summary>Quota windows split at the live forecaster's reset signals, so no checkpoint sees a later window.</summary>
    private static List<List<Snapshot>> Split(IReadOnlyList<Snapshot> history)
    {
        var result = new List<List<Snapshot>>();
        foreach (var reading in history)
        {
            if (result.Count == 0 || Forecast.LatestSeries([result[^1][^1], reading]).Count == 1) { result.Add([reading]); }
            else { result[^1].Add(reading); }
        }
        return result;
    }

    /// <summary>The Mac's BurnRateCalculator for one basis: a straight line from the readings in the lookback (or
    /// since the window opened) to the reset, holding flat when the burn is negligible.</summary>
    private static double? Raw(IReadOnlyList<Snapshot> series, double? lookbackHours, DateTimeOffset now)
    {
        if (series.Count < 2) { return null; }
        var latest = series[^1];
        double perHour;
        if (lookbackHours is { } hours)
        {
            var inWindow = series.Where(s => s.Timestamp >= latest.Timestamp.AddHours(-hours)).ToList();
            var span = (latest.Timestamp - inWindow[0].Timestamp).TotalHours;
            if (inWindow.Count < 2 || span <= 0.01) { return null; }
            perHour = (latest.UsedPercent - inWindow[0].UsedPercent) / span;
        }
        else
        {
            var span = (latest.Timestamp - latest.ResetAt.AddMinutes(-latest.WindowDurationMins)).TotalHours;
            if (span <= 0.01) { return null; }
            perHour = latest.UsedPercent / span;
        }
        return latest.UsedPercent + (perHour <= 0.01 ? 0 : perHour * (latest.ResetAt - now).TotalHours);
    }

    /// <summary>The report as the Mac's --forecastbacktest prints it, with its evidence bar for changing a default.</summary>
    internal static string Describe(Report report)
    {
        var text = new StringBuilder();
        var culture = CultureInfo.InvariantCulture;
        text.AppendLine("Forecast backtest (readings kept on this PC)");
        text.AppendLine(culture, $"  readings: {report.Readings} from {report.Earliest:yyyy-MM-dd HH:mm} to {report.Latest:yyyy-MM-dd HH:mm} UTC");
        text.AppendLine(culture, $"  completed windows: {report.CompletedWindows}");
        if (report.Scores.Count == 0)
        {
            text.AppendLine("  not enough evidence: no completed window was watched to within 6 hours of its reset");
            return text.ToString();
        }
        foreach (var s in report.Scores)
        {
            text.AppendLine(culture, $"  {s.Provider} {s.Window} {s.Method}: n={s.Checkpoints}, windows={s.Windows}, mean error={s.MeanAbsoluteError:0.0} pts, median={s.MedianAbsoluteError:0.0} pts, bias={s.Bias:+0.0;-0.0;0.0} pts");
        }
        text.AppendLine("  error is projected against the highest use reached; positive bias means forecasts ran low");
        foreach (var group in report.Scores.GroupBy(s => (s.Provider, s.Window)))
        {
            var best = group.MinBy(s => s.MeanAbsoluteError)!;
            text.AppendLine(best.Checkpoints < 24 || best.Windows < 3
                ? $"  {group.Key.Provider} {group.Key.Window}: not enough evidence to choose a method (needs 24 checkpoints across 3 windows)"
                : $"  {group.Key.Provider} {group.Key.Window}: {best.Method} was closest; a candidate for review, not an automatic change");
        }
        return text.ToString();
    }
}
