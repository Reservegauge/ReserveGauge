using System.Globalization;
using System.IO;
using System.Text.Json;

namespace ReserveGauge.Windows;

/// <param name="LowConfidence">The writer marked the reading as an estimate; the Mac keeps those out of forecast evidence.</param>
/// <param name="LimitId">Antigravity only: the model group, such as "antigravity:gemini-models". Null for one-quota providers.</param>
/// <param name="LimitName">Antigravity only: the model group's display name.</param>
/// <param name="ReportedSeries">Antigravity only: every group and window in the report, as <see cref="SeriesKey"/>s.</param>
internal sealed record Snapshot(string Provider, DateTimeOffset Timestamp, DateTimeOffset ResetAt, double UsedPercent, double RemainingPercent, double WindowDurationMins, double[]? ReportedWindows = null, bool? BridgeUsesLock = null, double[]? IdleWindows = null, bool LowConfidence = false,
    string? LimitId = null, string? LimitName = null, string[]? ReportedSeries = null)
{
    internal string WindowLabel => WindowDurationMins < 1_440 ? $"{Math.Round(WindowDurationMins / 60):0}h" : $"{Math.Round(WindowDurationMins / 1_440):0}d";

    /// <summary>One quota's history: the window length, prefixed by the model group when there is one.</summary>
    internal string SeriesKey => LimitId is { Length: > 0 } id
        ? $"{id}@{WindowDurationMins.ToString("0", CultureInfo.InvariantCulture)}"
        : WindowDurationMins.ToString("0", CultureInfo.InvariantCulture);

    internal bool IsPartnerGroup => Provider == "gemini" && AntigravityGroup.IsPartner(LimitId, LimitName);
}

internal enum PaceStatus { NoData, Safe, Watch, Risky, LimitLikely, Limited }

/// <summary>What a forecast rests on, as the Mac's Smart basis labels it.</summary>
internal enum ForecastBasis { Pace, UsualPattern, RecentDailyPace }

/// <param name="HoursToLimit">From now, when the limit arrives before the reset.</param>
/// <param name="Confidence">"Low", "Medium" or "High": how much data the forecast had, not how accurate it is.</param>
/// <param name="EvidenceStart">For the usual pattern, the span of quota history it was learnt from.</param>
/// <param name="RunOut">When the projection crosses 100% before the reset.</param>
internal sealed record ForecastAssessment(PaceStatus Status, double? ProjectedUsed, double? HoursToLimit, string Confidence = "Low",
    ForecastBasis Basis = ForecastBasis.Pace, DateTimeOffset? EvidenceStart = null, DateTimeOffset? EvidenceEnd = null, DateTimeOffset? RunOut = null)
{
    /// <summary>The Mac's evidence line: "Based on recent daily pace", "Based on usage across N days", or nothing.</summary>
    internal string? Evidence => Basis == ForecastBasis.RecentDailyPace ? "Based on recent daily pace"
        : EvidenceStart is { } start && EvidenceEnd is { } end && end > start
            ? $"Based on usage across {Math.Max(1, (int)Math.Ceiling((end - start).TotalDays))} {(Math.Ceiling((end - start).TotalDays) <= 1 ? "day" : "days")}"
            : null;
}

/// <summary>One quota window of one provider: its latest reading and where it is heading.</summary>
internal sealed record QuotaWindow(Snapshot Latest, ForecastAssessment Forecast)
{
    /// <summary>Only active windows in the latest complete provider report are current. Each Antigravity model group
    /// is its own series, so one group's figures never move another's forecast.</summary>
    /// <param name="includePartnerGroups">False hides Antigravity's Claude and GPT group, as the Mac's setting does.</param>
    internal static IReadOnlyList<QuotaWindow> For(string provider, IEnumerable<Snapshot> snapshots, DateTimeOffset? now = null, bool includePartnerGroups = true)
    {
        var current = now ?? DateTimeOffset.UtcNow;
        var mine = snapshots.Where(s => s.Provider == provider).ToList();
        if (mine.Count == 0) { return []; }
        var report = mine.Where(s => s.ReportedSeries is not null || s.ReportedWindows is not null).MaxBy(s => s.Timestamp);
        var newest = mine.Max(s => s.Timestamp);
        var newestGrouped = mine.Where(s => s.LimitId is { Length: > 0 }).Select(s => (DateTimeOffset?)s.Timestamp).Max();
        // A reading from before model groups were recorded gives way once a grouped one is as new.
        bool Superseded(Snapshot latest) => latest.LimitId is not { Length: > 0 } && newestGrouped is { } grouped && grouped >= latest.Timestamp;
        var order = report?.ReportedSeries is { Length: > 0 } reported ? reported : null;
        int Rank(Snapshot latest)
        {
            if (order is null || latest.LimitId is not { Length: > 0 } id) { return int.MaxValue; }
            var index = Array.FindIndex(order, entry => entry == latest.SeriesKey || entry.StartsWith(id + "@", StringComparison.Ordinal));
            return index < 0 ? int.MaxValue : index;
        }
        return mine.GroupBy(s => (LimitId: s.LimitId ?? "", s.WindowDurationMins))
            .Select(series => (Latest: series.MaxBy(s => s.Timestamp)!, Series: series))
            .Where(item => item.Latest.ResetAt > current
                && !(provider == "gemini" && !includePartnerGroups && item.Latest.IsPartnerGroup)
                && (report?.ReportedSeries is { Length: > 0 } reportedSeries
                    ? reportedSeries.Contains(item.Latest.SeriesKey, StringComparer.Ordinal)
                    : report?.ReportedWindows is { Length: > 0 } reportedWindows
                        ? reportedWindows.Contains(item.Latest.WindowDurationMins) && !Superseded(item.Latest)
                            // A newer report without model groups (written after a rollback to a version without them)
                            // replaces the groups read before it, until the next grouped report.
                            && !(report.LimitId is null && item.Latest.LimitId is { Length: > 0 } && item.Latest.Timestamp < report.Timestamp)
                        : newest - item.Latest.Timestamp < TimeSpan.FromHours(2) && !Superseded(item.Latest)))
            .OrderBy(item => Rank(item.Latest))
            .ThenBy(item => item.Latest.IsPartnerGroup)
            .ThenBy(item => item.Latest.LimitName ?? "", StringComparer.Ordinal)
            .ThenBy(item => item.Latest.LimitId ?? "", StringComparer.Ordinal)
            .ThenBy(item => item.Latest.WindowDurationMins)
            .Select(item => new QuotaWindow(item.Latest, ReserveGauge.Windows.Forecast.Assess(item.Series, current)))
            .ToList();
    }

    /// <summary>The window the taskbar shows: the chosen length (or the nearest a provider has), and across
    /// Antigravity's model groups the one with least remaining, sooner reset first on a tie.</summary>
    internal static QuotaWindow? ForStrip(IReadOnlyList<QuotaWindow> windows, bool preferLongWindow)
    {
        if (windows.Count == 0) { return null; }
        var pool = windows.Where(w => preferLongWindow ? w.Latest.WindowDurationMins >= 1_440 : w.Latest.WindowDurationMins < 1_440).ToList();
        if (pool.Count == 0) { pool = windows.ToList(); }
        var target = preferLongWindow ? pool.Max(w => w.Latest.WindowDurationMins) : pool.Min(w => w.Latest.WindowDurationMins);
        return windows.Select((window, index) => (Window: window, Index: index))
            .Where(item => item.Window.Latest.WindowDurationMins == target)
            .OrderBy(item => item.Window.Latest.RemainingPercent)
            .ThenBy(item => item.Window.Latest.ResetAt)
            .ThenBy(item => item.Index)
            .First().Window;
    }
}

internal static class Forecast
{
    // The Mac's Smart forecast (ForecastEngine, RecentQuotaForecast and AppState, v1.0.135), for one window's readings.

    /// <summary>A used-percent drop this large means the provider reset or corrected the window.</summary>
    private const double ResetDrop = 12;
    private static readonly TimeSpan ResetShift = TimeSpan.FromMinutes(10);
    /// <summary>Windows only: the Mac extrapolates readings 36 seconds apart, which turns one percentage tick into
    /// "limit within the hour". A burn rate here needs at least this span.</summary>
    private static readonly TimeSpan ShortestSpan = TimeSpan.FromMinutes(15);

    /// <summary>Short windows take the first viable pace of the last 1, 3 or 6 hours, then the window so far.
    /// Weekly and monthly windows start from the pace since the window opened, use the recency-weighted pattern of the
    /// last 14 days once two days are covered, and switch to the last day's pace when that runs out sooner.</summary>
    internal static ForecastAssessment Assess(IEnumerable<Snapshot> readings, DateTimeOffset? at = null)
    {
        var all = readings.OrderBy(s => s.Timestamp).ToList();
        if (all.Count == 0) { return new(PaceStatus.NoData, null, null); }
        var now = at ?? all[^1].Timestamp;
        var sorted = all.Where(s => s.Timestamp <= now).ToList();
        if (sorted.Count == 0) { return new(PaceStatus.NoData, null, null); }
        var cycle = LatestSeries(sorted);
        var latest = cycle[^1];
        var used = latest.UsedPercent;
        if (latest.ResetAt <= now) { return new(PaceStatus.NoData, null, null); }
        if (used >= 100) { return new(PaceStatus.Limited, 100, 0, "High"); }
        var hoursLeft = (latest.ResetAt - now).TotalHours;
        var isLong = latest.WindowDurationMins >= 1_440;

        ForecastAssessment result;
        if ((isLong ? SinceWindowStart(cycle) : RecentBurn(cycle)) is not { } burn)
        {
            // Not enough activity: the Mac holds the projection at the current figure; Windows shows no projection.
            result = new(StatusFor(used), null, null);
        }
        else if (burn.PerHour <= 0.01)
        {
            result = new(StatusFor(used), used, null, Confidence(burn.Samples));
        }
        else
        {
            var projected = used + burn.PerHour * hoursLeft;
            var toLimit = (100 - used) / burn.PerHour;
            var before = toLimit < hoursLeft;
            var status = toLimit < 1 && before ? PaceStatus.LimitLikely : projected > 100 ? PaceStatus.Risky : projected >= 80 ? PaceStatus.Watch : PaceStatus.Safe;
            result = new(status, projected, before ? toLimit : null, Confidence(burn.Samples), RunOut: before ? now.AddHours(toLimit) : null);
        }
        if (!isLong) { return result; }

        if (UsualPattern(latest, sorted, now) is { } pattern)
        {
            var runOut = RunOutOnLine(now, used, pattern.Projected, latest.ResetAt);
            result = result with
            {
                ProjectedUsed = pattern.Projected, RunOut = runOut, HoursToLimit = runOut is { } r ? (r - now).TotalHours : null,
                Confidence = pattern.Days >= 7 ? "High" : "Medium", Basis = ForecastBasis.UsualPattern,
                EvidenceStart = pattern.Start, EvidenceEnd = pattern.End,
            };
        }
        // A week has room to spare, so long windows only warn when the projection lands within 5% of the cap.
        result = result with { Status = WeeklyStatus(result.ProjectedUsed ?? used, used) };
        return RecentDailyPace(result, sorted, used, latest.ResetAt, now);
    }

    /// <summary>The most recent run of readings, split where the used figure drops sharply or the reset time moves.</summary>
    internal static List<Snapshot> LatestSeries(IReadOnlyList<Snapshot> sorted)
    {
        var start = 0;
        for (var i = 1; i < sorted.Count; i++)
        {
            if (sorted[i].UsedPercent < sorted[i - 1].UsedPercent - ResetDrop || (sorted[i].ResetAt - sorted[i - 1].ResetAt).Duration() > ResetShift) { start = i; }
        }
        return sorted.Skip(start).ToList();
    }

    private static (double PerHour, int Samples)? SinceWindowStart(IReadOnlyList<Snapshot> cycle)
    {
        if (cycle.Count < 2) { return null; }
        var latest = cycle[^1];
        var hours = (latest.Timestamp - latest.ResetAt.AddMinutes(-latest.WindowDurationMins)).TotalHours;
        return hours > 0.01 ? (latest.UsedPercent / hours, cycle.Count) : null;
    }

    private static (double PerHour, int Samples)? RecentBurn(IReadOnlyList<Snapshot> cycle)
    {
        if (cycle.Count < 2) { return null; }
        var latest = cycle[^1];
        foreach (var lookback in new[] { 1, 3, 6 })
        {
            var inWindow = cycle.Where(s => s.Timestamp >= latest.Timestamp.AddHours(-lookback)).ToList();
            var span = latest.Timestamp - inWindow[0].Timestamp;
            if (inWindow.Count >= 2 && span >= ShortestSpan) { return ((latest.UsedPercent - inWindow[0].UsedPercent) / span.TotalHours, inWindow.Count); }
        }
        return SinceWindowStart(cycle);
    }

    private static PaceStatus StatusFor(double used) => used >= 100 ? PaceStatus.Limited : used >= 80 ? PaceStatus.Watch : PaceStatus.Safe;

    internal static PaceStatus WeeklyStatus(double projected, double used) =>
        used >= 100 ? PaceStatus.Limited : projected > 100 ? PaceStatus.Risky : projected >= 95 ? PaceStatus.Watch : PaceStatus.Safe;

    /// <summary>The Mac's input confidence from the number of readings behind a pace.</summary>
    internal static string Confidence(int samples) => samples < 5 ? "Low" : samples >= 24 ? "High" : "Medium";

    /// <summary>Where a straight line from (now, used) to (reset, projected) crosses 100%; null unless before the reset.</summary>
    internal static DateTimeOffset? RunOutOnLine(DateTimeOffset now, double used, double projected, DateTimeOffset reset)
    {
        if (projected <= 100 || used >= 100 || projected <= used) { return null; }
        var at = now + (reset - now) * ((100 - used) / (projected - used));
        return at < reset ? at : null;
    }

    /// <summary>Quota-percentage deltas from the latest 14 days, including partial cycles, with a seven-day half-life.
    /// Gaps over a day and reset jumps are never counted as idle time or burn, and a correction followed by a rebound
    /// counts only progress beyond the previous high. Needs two observed days.</summary>
    internal static (double Projected, DateTimeOffset Start, DateTimeOffset End, double Days)? UsualPattern(Snapshot current, IReadOnlyList<Snapshot> history, DateTimeOffset now)
    {
        var duration = current.WindowDurationMins;
        if (duration < 6 * 1_440 || current.LowConfidence || current.Timestamp > now || now - current.Timestamp > TimeSpan.FromHours(1) || current.ResetAt <= now) { return null; }
        var cutoff = now.AddDays(-14);
        // Duplicate observations merge, so how often a reading is taken cannot change the estimate.
        var readings = history.Where(s => !s.LowConfidence && s.Timestamp <= current.Timestamp && Math.Abs(s.WindowDurationMins - duration) <= 1)
            .GroupBy(s => s.Timestamp).Select(g => g.MaxBy(s => s.UsedPercent)!).OrderBy(s => s.Timestamp).ToList();
        if (readings.Count < 2) { return null; }
        var decay = Math.Log(2) / (7 * 86_400);
        double weightedBurn = 0, weightedSeconds = 0, covered = 0;
        DateTimeOffset? first = null, last = null;
        var highWater = readings[0].UsedPercent;
        for (var i = 1; i < readings.Count; i++)
        {
            var (a, b) = (readings[i - 1], readings[i]);
            var seconds = (b.Timestamp - a.Timestamp).TotalSeconds;
            if ((a.ResetAt - b.ResetAt).Duration() > ResetShift) { highWater = b.UsedPercent; continue; }
            var previousHigh = highWater;
            highWater = Math.Max(highWater, b.UsedPercent);
            if (seconds <= 0 || seconds > 86_400 || b.Timestamp <= cutoff
                || a.Timestamp < a.ResetAt.AddMinutes(-duration - 60) || b.Timestamp > b.ResetAt) { continue; }
            var start = a.Timestamp > cutoff ? a.Timestamp : cutoff;
            var end = b.Timestamp;
            // The exponential weight is integrated over the interval rather than applied per reading.
            var weight = (Math.Exp(decay * (end - now).TotalSeconds) - Math.Exp(decay * (start - now).TotalSeconds)) / decay;
            weightedBurn += (highWater - previousHigh) / seconds * weight;
            weightedSeconds += weight;
            covered += (end - start).TotalSeconds;
            first = first is { } f && f < start ? f : start;
            last = last is { } l && l > end ? l : end;
        }
        if (covered < 2 * 86_400 || weightedSeconds <= 0 || first is null || last is null) { return null; }
        var projected = current.UsedPercent + weightedBurn / weightedSeconds * (current.ResetAt - now).TotalSeconds;
        return (projected, first.Value, last.Value, covered / 86_400);
    }

    /// <summary>The Mac's conservative choice: a sustained last day (18 of the latest 24 hours, same quota) replaces
    /// the usual forecast when it runs out sooner, or ends higher where neither runs out.</summary>
    private static ForecastAssessment RecentDailyPace(ForecastAssessment usual, IReadOnlyList<Snapshot> sorted, double used, DateTimeOffset reset, DateTimeOffset now)
    {
        if (usual.Status is PaceStatus.Limited or PaceStatus.NoData || reset <= now) { return usual; }
        var usualEnd = usual.ProjectedUsed ?? used;
        var matching = sorted.Where(s => !s.LowConfidence && (s.ResetAt - reset).Duration() <= ResetShift).ToList();
        if (matching.Count == 0 || now - matching[^1].Timestamp > TimeSpan.FromHours(1)) { return usual; }
        var cycle = LatestSeries(matching);
        var latest = cycle[^1];
        var windowStart = latest.ResetAt.AddMinutes(-latest.WindowDurationMins);
        var start = cycle.FirstOrDefault(s => s.Timestamp >= latest.Timestamp.AddDays(-1) && s.Timestamp >= windowStart);
        if (start is null || latest.Timestamp - start.Timestamp < TimeSpan.FromHours(18) || latest.UsedPercent < start.UsedPercent) { return usual; }
        var rate = (latest.UsedPercent - start.UsedPercent) / (latest.Timestamp - start.Timestamp).TotalHours;
        var recentEnd = used + rate * (reset - now).TotalHours;
        var recentOut = RunOutOnLine(now, used, recentEnd, reset);
        if (usual.RunOut is { } usualOut ? recentOut is null || recentOut >= usualOut : recentOut is null && recentEnd <= usualEnd) { return usual; }
        return usual with
        {
            Status = WeeklyStatus(recentEnd, used), ProjectedUsed = recentEnd, RunOut = recentOut,
            HoursToLimit = recentOut is { } r ? (r - now).TotalHours : null, Confidence = "Medium", Basis = ForecastBasis.RecentDailyPace,
        };
    }

    /// <summary>"runs out Wed 01:01 · 1d 5h early", worded as on the Mac; null unless the limit arrives before the reset.</summary>
    internal static string? RunOut(QuotaWindow window) =>
        RunOutAt(window) is { } at ? $"runs out {at.ToLocalTime().ToString("ddd HH:mm", CultureInfo.InvariantCulture)} · {Span(window.Latest.ResetAt - at)} early" : null;

    /// <summary>When the quota hits its limit at the current pace; null unless that is before the reset.</summary>
    internal static DateTimeOffset? RunOutAt(QuotaWindow window)
    {
        var at = window.Forecast.RunOut ?? (window.Forecast.HoursToLimit is { } hours ? window.Latest.Timestamp.AddHours(hours) : null);
        return at < window.Latest.ResetAt ? at : null;
    }

    internal static string Span(TimeSpan left) =>
        left <= TimeSpan.Zero ? "now" : left.TotalDays >= 1 ? $"{(int)left.TotalDays}d {left.Hours}h" : $"{(int)left.TotalHours}h {left.Minutes}m";

    internal static string TrayText(IReadOnlyList<Snapshot> snapshots)
    {
        var settings = AppSettings.Current;
        var parts = new List<string>();
        foreach (var provider in ProviderInfo.All)
        {
            var choice = settings.For(provider.Key);
            if (!choice.Enabled || !choice.OnStrip) { continue; }
            var windows = QuotaWindow.For(provider.Key, snapshots, includePartnerGroups: true);
            if (QuotaWindow.ForStrip(windows, settings.StripShowsLongWindow) is not { } window) { continue; }
            parts.Add($"{provider.ShortName} {settings.Meter(window.Latest.UsedPercent):0}%");
        }
        var text = parts.Count == 0 ? "ReserveGauge" : $"{(settings.ShowRemaining ? "Left" : "Used")}: {string.Join(" · ", parts)}";
        return text.Length <= 63 ? text : text[..63];
    }
}

/// <summary>Keeps the history file small: everything from the last two days, one reading an hour
/// per window up to two weeks, nothing older. Unreadable lines are dropped.</summary>
internal static class History
{
    internal static void Compact(string path, DateTimeOffset now, long whenLargerThan = 512 * 1024)
    {
        try
        {
            if (!File.Exists(path)) { return; }
            using var lease = QuotaHistoryFile.TryLock(path);
            if (lease is null) { return; }
            var recent = new List<(DateTimeOffset At, string Line)>();
            var hourly = new Dictionary<(string, string, double, long), (DateTimeOffset At, string Line)>();
            (DateTimeOffset At, bool Locked)? bridge = null;
            var read = 0;
            using (var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read))
            {
                if (file.Length <= whenLargerThan) { return; }
                file.Seek(-1, SeekOrigin.End);
                if (file.ReadByte() != '\n') { return; }
                file.Position = 0;
                using var reader = new StreamReader(file);
                while (reader.ReadLine() is { } line)
                {
                    if (SnapshotReader.Parse(line) is not { } reading) { continue; }
                    read++;
                    if (reading.BridgeUsesLock is { } locked && (bridge is null || reading.Timestamp >= bridge.Value.At))
                    {
                        bridge = (reading.Timestamp, locked);
                    }
                    var age = now - reading.Timestamp;
                    if (age <= TimeSpan.FromDays(2)) { recent.Add((reading.Timestamp, line)); continue; }
                    if (age > TimeSpan.FromDays(14)) { continue; }
                    // Each Antigravity model group keeps its own hourly reading.
                    var slot = (reading.Provider, reading.LimitId ?? "", reading.WindowDurationMins, reading.Timestamp.ToUnixTimeSeconds() / 3600);
                    if (!hourly.TryGetValue(slot, out var kept) || reading.Timestamp >= kept.At) { hourly[slot] = (reading.Timestamp, line); }
                }
            }
            // A separately installed legacy status-line bridge does not take the lease.
            // Leave its history alone until the updated bridge has written a reading.
            if (bridge is { Locked: false }) { return; }
            // Nothing has aged out since the last pass: rewriting the same lines would only wear the disk.
            if (hourly.Count + recent.Count == read) { return; }
            // Windows needs the data handle closed before replacement. The separate
            // writer lock is still held until the replacement has completed.
            var temporary = path + ".tmp";
            File.WriteAllLines(temporary, hourly.Values.Concat(recent).OrderBy(r => r.At).Select(r => r.Line));
            File.Move(temporary, path, overwrite: true);
        }
        // Another writer has the file; the next refresh tries again.
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { }
    }
}

internal static class SnapshotReader
{
    internal static IReadOnlyList<Snapshot> Read(string path, IReadOnlyList<Snapshot>? fallback = null)
    {
        try
        {
            if (!File.Exists(path)) { return []; }
            using var lease = QuotaHistoryFile.TryLock(path);
            if (lease is not null)
            {
                using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
                using var reader = new StreamReader(stream);
                var snapshots = new List<Snapshot>();
                while (reader.ReadLine() is { } line)
                {
                    if (Parse(line) is { } reading) { snapshots.Add(reading); }
                }
                return snapshots;
            }
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { }
        return fallback ?? [];
    }

    /// <summary>Null for anything that is not a complete reading from a known provider. Model groups are read for
    /// Antigravity only: Claude's status-line bridge also writes a limit id, and its readings must stay one series
    /// with the account readings.</summary>
    internal static Snapshot? Parse(string line)
    {
        try
        {
            using var document = JsonDocument.Parse(line);
            var root = document.RootElement;
            if (!(root.ValueKind == JsonValueKind.Object
                && Text(root, "provider") is { } provider && ProviderInfo.All.Any(p => p.Key == provider)
                && DateTimeOffset.TryParse(Text(root, "timestamp"), out var timestamp)
                && DateTimeOffset.TryParse(Text(root, "resetAt"), out var resetAt)
                && Number(root, "usedPercent") is >= 0 and <= 100 and { } used
                && Number(root, "remainingPercent") is >= 0 and <= 100 and { } remaining
                && Number(root, "windowDurationMins") is > 0 and { } duration && double.IsFinite(duration))) { return null; }
            var grouped = provider == "gemini";
            return new Snapshot(provider, timestamp, resetAt, used, remaining, duration, Windows(root, "reportedWindows"),
                Text(root, "source") == "claude.statusline" ? Number(root, "historyLock") == 1 : null, Windows(root, "idleWindows"),
                Text(root, "sourceConfidence") == "low",
                grouped ? Trimmed(root, "limitId") : null,
                grouped && Trimmed(root, "limitName") is { } name ? AntigravityGroup.DisplayName(name) : null,
                grouped ? Series(root) : null);
        }
        catch (JsonException) { return null; }

        static string? Trimmed(JsonElement root, string name) => Text(root, name)?.Trim() is { Length: > 0 } text ? text : null;

        static string[]? Series(JsonElement root)
        {
            if (!root.TryGetProperty("reportedSeries", out var value) || value.ValueKind != JsonValueKind.Array) { return null; }
            var series = new List<string>();
            foreach (var entry in value.EnumerateArray())
            {
                if (entry.ValueKind != JsonValueKind.String || entry.GetString() is not { Length: > 0 } key) { return null; }
                series.Add(key);
            }
            return series.Count == 0 ? null : series.ToArray();
        }

        static double[]? Windows(JsonElement root, string name)
        {
            if (!root.TryGetProperty(name, out var value) || value.ValueKind != JsonValueKind.Array) { return null; }
            var windows = new List<double>();
            foreach (var window in value.EnumerateArray())
            {
                if (window.ValueKind != JsonValueKind.Number || !window.TryGetDouble(out var minutes)
                    || !double.IsFinite(minutes) || minutes <= 0) { return null; }
                windows.Add(minutes);
            }
            return windows.Count == 0 ? null : windows.ToArray();
        }

        static string? Text(JsonElement root, string name) => root.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
        static double? Number(JsonElement root, string name) => root.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.Number && v.TryGetDouble(out var n) ? n : null;
    }
}
