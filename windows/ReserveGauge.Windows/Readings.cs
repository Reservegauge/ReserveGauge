using System.Globalization;
using System.IO;
using System.Text.Json;

namespace ReserveGauge.Windows;

internal sealed record Snapshot(string Provider, DateTimeOffset Timestamp, DateTimeOffset ResetAt, double UsedPercent, double RemainingPercent, double WindowDurationMins, double[]? ReportedWindows = null, bool? BridgeUsesLock = null, double[]? IdleWindows = null)
{ internal string WindowLabel => WindowDurationMins < 1_440 ? $"{Math.Round(WindowDurationMins / 60):0}h" : $"{Math.Round(WindowDurationMins / 1_440):0}d"; }

internal enum PaceStatus { NoData, Safe, Watch, Risky, LimitLikely, Limited }

/// <param name="Early">A multi-day window judged on less than 18 hours of history, as the Mac requires for daily pace.</param>
internal sealed record ForecastAssessment(PaceStatus Status, double? ProjectedUsed, double? HoursToLimit, bool Early = false);

/// <summary>One quota window of one provider: its latest reading and where it is heading.</summary>
internal sealed record QuotaWindow(Snapshot Latest, ForecastAssessment Forecast)
{
    /// <summary>Only active windows in the latest complete provider report are current.</summary>
    internal static IReadOnlyList<QuotaWindow> For(string provider, IEnumerable<Snapshot> snapshots, DateTimeOffset? now = null)
    {
        var current = now ?? DateTimeOffset.UtcNow;
        var mine = snapshots.Where(s => s.Provider == provider).ToList();
        if (mine.Count == 0) { return []; }
        var report = mine.Where(s => s.ReportedWindows is not null).MaxBy(s => s.Timestamp);
        var newest = mine.Max(s => s.Timestamp);
        return mine.GroupBy(s => s.WindowDurationMins)
            .Select(series => (Latest: series.MaxBy(s => s.Timestamp)!, Series: series))
            .Where(item => item.Latest.ResetAt > current
                && (report is null
                    ? newest - item.Latest.Timestamp < TimeSpan.FromHours(2)
                    : report.ReportedWindows!.Contains(item.Latest.WindowDurationMins)))
            .OrderBy(item => item.Latest.WindowDurationMins)
            .Select(item => new QuotaWindow(item.Latest, ReserveGauge.Windows.Forecast.Assess(item.Series)))
            .ToList();
    }
}

internal static class Forecast
{
    /// <summary>Burn rate over a recent span of the current window. Two readings a minute apart would
    /// turn a single percentage tick into "limit within the hour", so at least 15 minutes are needed.</summary>
    internal static ForecastAssessment Assess(IEnumerable<Snapshot> series)
    {
        var points = series.OrderBy(s => s.Timestamp).ToList();
        var current = points[^1];
        if (current.UsedPercent >= 99.5) { return new(PaceStatus.Limited, null, null); }
        var lookback = TimeSpan.FromHours(current.WindowDurationMins < 1_440 ? 1 : 24);
        var earlier = points.FirstOrDefault(s => current.Timestamp - s.Timestamp <= lookback && (s.ResetAt - current.ResetAt).Duration() < TimeSpan.FromMinutes(10));
        var low = current.RemainingPercent <= 10;
        if (earlier is null || current.Timestamp - earlier.Timestamp < TimeSpan.FromMinutes(15) || current.ResetAt <= current.Timestamp)
        {
            return new(low ? PaceStatus.Watch : PaceStatus.NoData, null, null);
        }
        var burnPerHour = Math.Max(0, current.UsedPercent - earlier.UsedPercent) / (current.Timestamp - earlier.Timestamp).TotalHours;
        var projected = current.UsedPercent + burnPerHour * (current.ResetAt - current.Timestamp).TotalHours;
        var thin = current.WindowDurationMins >= 1_440 && current.Timestamp - earlier.Timestamp < TimeSpan.FromHours(18);
        if (projected < 100) { return new(low || projected >= 90 ? PaceStatus.Watch : PaceStatus.Safe, projected, null, thin); }
        var hours = (100 - current.UsedPercent) / burnPerHour;
        return new(hours < 1 ? PaceStatus.LimitLikely : PaceStatus.Risky, projected, hours, thin);
    }

    /// <summary>"runs out Wed 01:01 · 1d 5h early", worded as on the Mac; null unless the limit arrives before the reset.</summary>
    internal static string? RunOut(QuotaWindow window)
    {
        if (window.Forecast.HoursToLimit is not { } hours) { return null; }
        var at = window.Latest.Timestamp.AddHours(hours);
        var early = window.Latest.ResetAt - at;
        return early <= TimeSpan.Zero ? null : $"runs out {at.ToLocalTime().ToString("ddd HH:mm", CultureInfo.InvariantCulture)} · {Span(early)} early";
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
            var windows = QuotaWindow.For(provider.Key, snapshots);
            if (windows.Count == 0) { continue; }
            var window = settings.StripShowsLongWindow ? windows[^1] : windows[0];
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
            var hourly = new Dictionary<(string, double, long), (DateTimeOffset At, string Line)>();
            (DateTimeOffset At, bool Locked)? bridge = null;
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
                    if (reading.BridgeUsesLock is { } locked && (bridge is null || reading.Timestamp >= bridge.Value.At))
                    {
                        bridge = (reading.Timestamp, locked);
                    }
                    var age = now - reading.Timestamp;
                    if (age <= TimeSpan.FromDays(2)) { recent.Add((reading.Timestamp, line)); continue; }
                    if (age > TimeSpan.FromDays(14)) { continue; }
                    var slot = (reading.Provider, reading.WindowDurationMins, reading.Timestamp.ToUnixTimeSeconds() / 3600);
                    if (!hourly.TryGetValue(slot, out var kept) || reading.Timestamp >= kept.At) { hourly[slot] = (reading.Timestamp, line); }
                }
            }
            // A separately installed legacy status-line bridge does not take the lease.
            // Leave its history alone until the updated bridge has written a reading.
            if (bridge is { Locked: false }) { return; }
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

    /// <summary>Null for anything that is not a complete reading from a known provider.</summary>
    internal static Snapshot? Parse(string line)
    {
        try
        {
            using var document = JsonDocument.Parse(line);
            var root = document.RootElement;
            return root.ValueKind == JsonValueKind.Object
                && Text(root, "provider") is { } provider && ProviderInfo.All.Any(p => p.Key == provider)
                && DateTimeOffset.TryParse(Text(root, "timestamp"), out var timestamp)
                && DateTimeOffset.TryParse(Text(root, "resetAt"), out var resetAt)
                && Number(root, "usedPercent") is >= 0 and <= 100 and { } used
                && Number(root, "remainingPercent") is >= 0 and <= 100 and { } remaining
                && Number(root, "windowDurationMins") is > 0 and { } duration && double.IsFinite(duration)
                ? new Snapshot(provider, timestamp, resetAt, used, remaining, duration, Windows(root, "reportedWindows"),
                    Text(root, "source") == "claude.statusline" ? Number(root, "historyLock") == 1 : null, Windows(root, "idleWindows"))
                : null;
        }
        catch (JsonException) { return null; }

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
