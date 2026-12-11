using System.Globalization;
using System.IO;
using System.Text.RegularExpressions;

namespace ReserveGauge.Windows;

/// <summary>The Mac's Data and Diagnostics tools (AppState.exportCSV, resetLocalHistory and diagnosticsText).
/// Demo mode offers none of the history tools: it must never export or delete personal history.</summary>
internal static class HistoryTools
{
    internal const string IssuesPage = "https://github.com/Reservegauge/ReserveGauge/issues/new";

    /// <summary>Every reading as CSV, oldest first, ending with its model group's id and name (blank for a provider
    /// with one quota). Modelled on the Mac's export, but these are this app's own columns. False when the file could not be written.</summary>
    internal static bool ExportCsv(IEnumerable<Snapshot> readings, string destination)
    {
        static string Time(DateTimeOffset at) => at.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture);
        static string Number(double value) => value.ToString(CultureInfo.InvariantCulture);
        // RFC 4180: a cell holding a comma, quote or line break is quoted, with its quotes doubled.
        static string Cell(string? value) => value is null ? "" : value.IndexOfAny([',', '"', '\r', '\n']) < 0 ? value : $"\"{value.Replace("\"", "\"\"", StringComparison.Ordinal)}\"";
        var rows = new List<string> { "timestamp,provider,window,usedPercent,remainingPercent,resetAt,windowStart,confidence,limitId,limitName" };
        rows.AddRange(readings.OrderBy(r => r.Timestamp).Select(r => string.Join(',',
            Time(r.Timestamp), r.Provider, r.WindowLabel, Number(r.UsedPercent), Number(r.RemainingPercent),
            Time(r.ResetAt), Time(r.ResetAt.AddMinutes(-r.WindowDurationMins)), r.LowConfidence ? "low" : "high", Cell(r.LimitId), Cell(r.LimitName))));
        try
        {
            File.WriteAllText(destination + ".tmp", string.Join("\n", rows) + "\n");
            File.Move(destination + ".tmp", destination, overwrite: true);
            return true;
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException) { return false; }
    }

    /// <summary>Clears the saved quota readings, which the forecasts are built from, under the writers' lock.
    /// Provider session logs and the usage cache made from them stay. False when the history is busy or could not be removed.</summary>
    internal static bool ResetHistory(string snapshotsPath)
    {
        try
        {
            using var lease = QuotaHistoryFile.TryLock(snapshotsPath, 15);
            if (lease is null) { return false; }
            File.Delete(snapshotsPath);
            return true;
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { return false; }
    }

    /// <summary>What a bug report needs: version, mode, each provider's state and readings. Redacted before it leaves.</summary>
    internal static string Diagnostics(AppSettings settings, IReadOnlyList<Snapshot> snapshots, IReadOnlyDictionary<string, string> notes, DateTimeOffset now)
    {
        var lines = new List<string>
        {
            "ReserveGauge diagnostics",
            $"version: {Updates.Current} (Windows {Environment.OSVersion.Version})",
            $"mode: {(settings.DemoMode ? "demo" : "live")}",
            $"alerts: {(settings.AlertsEnabled ? settings.AlertsSnoozed(now) ? "snoozed" : "on" : "off")}",
            $"claude hooks: {(ClaudeHooks.IsInstalled() ? "on" : "off")}",
            $"antigravity partner models: {(settings.ShowAntigravityPartnerModels ? "on" : "off")}",
        };
        foreach (var provider in ProviderInfo.All)
        {
            if (!settings.For(provider.Key).Enabled) { lines.Add($"{provider.Name}: off"); continue; }
            var windows = QuotaWindow.For(provider.Key, snapshots, now, includePartnerGroups: true);
            var newest = snapshots.Where(s => s.Provider == provider.Key).Select(s => (DateTimeOffset?)s.Timestamp).Max();
            var state = newest is { } at ? $"last reading {Forecast.Span(now - at)} ago" : "no readings";
            var quota = string.Join(", ", windows.Select(w => $"{Group(w.Latest)}{w.Latest.WindowLabel} used {w.Latest.UsedPercent:0}%, {w.Forecast.Status}"));
            lines.Add($"{provider.Name}: {state}{(quota.Length > 0 ? "; " + quota : "")}");
            if (notes.TryGetValue(provider.Key, out var note) && note.Length > 0) { lines.Add($"  note: {note}"); }
        }
        return Redact(string.Join(Environment.NewLine, lines), Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), Environment.UserName);

        // Antigravity's model group, marked when the dashboard hides it.
        string Group(Snapshot latest) => latest.LimitId is null ? ""
            : $"{latest.LimitName ?? latest.LimitId}{(latest.IsPartnerGroup && !settings.ShowAntigravityPartnerModels ? " (hidden)" : "")} ";
    }

    /// <summary>The Mac's AppLogger.redact patterns, plus account ids and anything naming this PC's user.</summary>
    internal static string Redact(string text, string userProfile, string userName)
    {
        (string Pattern, string With)[] patterns =
        [
            (@"(?i)\b(?:gh[pousr]_|github_pat_)[A-Za-z0-9_]+", "<token>"),
            (@"\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+", "<token>"),
            (@"(?i)\bBearer\s+[^\s,;""]+", "Bearer <token>"),
            (@"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}", "<email>"),
            (@"(?i)(sk|pk|tok|key|bearer|secret)[-_a-z0-9]{8,}", "<token>"),
            (@"https?://\S*?(code|token|verify|auth)\S*", "<auth-url>"),
            (@"(?i)\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b", "<id>"),
        ];
        if (userProfile.Length > 0) { text = text.Replace(userProfile, "%USERPROFILE%", StringComparison.OrdinalIgnoreCase); }
        foreach (var (pattern, with) in patterns) { text = Regex.Replace(text, pattern, with); }
        // Any other path or mention that still names the user.
        return userName.Length > 1 ? Regex.Replace(text, $@"(?i)\b{Regex.Escape(userName)}\b", "<user>") : text;
    }
}
