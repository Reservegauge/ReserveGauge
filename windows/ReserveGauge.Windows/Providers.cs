using System.Diagnostics;
using System.IO;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text.Json;

namespace ReserveGauge.Windows;

/// <summary>Live Claude, Grok and Gemini quota readers. Tokens are read locally, sent only to the
/// provider's own endpoint, and never logged or stored. Gemini goes through the Antigravity CLI.</summary>
internal static class ProviderFetcher
{
    private static readonly HttpClient Http = new() { Timeout = TimeSpan.FromSeconds(15) };

    /// <summary>The latest overage report from Claude's usage reply, kept in memory only; null until one arrives.</summary>
    internal static ExtraUsage? ClaudeOverage { get; private set; }
    private static readonly string Home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);

    internal static async Task<(List<Snapshot> Snapshots, string Status)> FetchClaudeAsync()
    {
        var (token, problem) = await ClaudeSignIn.TokenAsync(Path.Combine(Home, ".claude", ".credentials.json"), ClaudeSignIn.RenewWithClaudeCodeAsync, DateTimeOffset.UtcNow);
        if (token is null) { return ([], problem); }

        using var request = new HttpRequestMessage(HttpMethod.Get, "https://api.anthropic.com/api/oauth/usage");
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
        request.Headers.Add("anthropic-beta", "oauth-2025-04-20");
        try
        {
            using var response = await Http.SendAsync(request);
            if (!response.IsSuccessStatusCode) { return ([], $"Claude usage returned HTTP {(int)response.StatusCode}."); }
            using var document = JsonDocument.Parse(await response.Content.ReadAsStringAsync());
            var snapshots = ParseClaudeUsage(document.RootElement, DateTimeOffset.UtcNow);
            ClaudeOverage = ExtraUsage.Parse(document.RootElement);
            if (snapshots.Count > 0) { return (snapshots, "ok"); }
            return ([], IsAllIdle(document.RootElement) ? "No active Claude usage window." : "Claude usage had an unrecognised shape.");
        }
        catch (Exception exception) when (exception is HttpRequestException or TaskCanceledException or JsonException) { return ([], "Claude usage could not be reached."); }
    }

    internal static List<Snapshot> ParseClaudeUsage(JsonElement root, DateTimeOffset now)
    {
        if (root.ValueKind != JsonValueKind.Object) { return []; }
        var snapshots = new List<Snapshot>();
        var idle = new List<double>();
        foreach (var (key, minutes) in ClaudeWindows)
        {
            if (!root.TryGetProperty(key, out var window) || window.ValueKind == JsonValueKind.Null) { continue; }
            if (IsIdle(window)) { idle.Add(minutes); continue; }
            if (window.ValueKind != JsonValueKind.Object
                || !window.TryGetProperty("utilization", out var u) || u.ValueKind != JsonValueKind.Number
                || !u.TryGetDouble(out var used) || used is < 0 or > 100 || !double.IsFinite(used)
                || !window.TryGetProperty("resets_at", out var r) || r.ValueKind != JsonValueKind.String
                || !DateTimeOffset.TryParse(r.GetString(), out var reset)) { return []; }
            snapshots.Add(new Snapshot("claude", now, reset, used, 100 - used, minutes));
        }
        return idle.Count == 0 ? snapshots : snapshots.Select(snapshot => snapshot with { IdleWindows = idle.ToArray() }).ToList();
    }

    private static readonly (string Key, double Minutes)[] ClaudeWindows = [("five_hour", 300), ("seven_day", 10_080)];

    /// <summary>A window nobody has started yet: nothing used and no reset time. As on the Mac, it is
    /// inactive, not a fault in the rest of the report.</summary>
    private static bool IsIdle(JsonElement window) =>
        window.ValueKind == JsonValueKind.Object
        && window.TryGetProperty("utilization", out var used) && used.ValueKind == JsonValueKind.Number && used.GetDouble() == 0
        && (!window.TryGetProperty("resets_at", out var reset) || reset.ValueKind == JsonValueKind.Null);

    private static bool IsAllIdle(JsonElement root)
    {
        if (root.ValueKind != JsonValueKind.Object) { return false; }
        var present = ClaudeWindows.Select(w => root.TryGetProperty(w.Key, out var window) ? window : default)
            .Where(window => window.ValueKind is not (JsonValueKind.Undefined or JsonValueKind.Null)).ToList();
        return present.Count > 0 && present.All(IsIdle);
    }

    internal static async Task<(List<Snapshot> Snapshots, string Status)> FetchGrokAsync()
    {
        var (token, problem) = await GrokSignIn.TokenAsync(Path.Combine(Home, ".grok", "auth.json"), GrokSignIn.RenewWithGrokAsync, DateTimeOffset.UtcNow);
        if (token is null) { return ([], problem); }
        try
        {
            // Unified billing reports weekly credits in this view; older plans only fill the monthly one.
            var (credits, failure) = await GrokBillingAsync(token, "?format=credits");
            if (credits is null) { return ([], failure); }
            using (credits)
            {
                if (ParseGrokCredits(credits.RootElement, DateTimeOffset.UtcNow) is { } current) { return ([current], "ok"); }
            }
            var (monthly, monthlyFailure) = await GrokBillingAsync(token, "");
            if (monthly is null) { return ([], monthlyFailure); }
            using (monthly) { return ParseGrokMonthly(monthly.RootElement, DateTimeOffset.UtcNow); }
        }
        catch (Exception exception) when (exception is HttpRequestException or TaskCanceledException or JsonException) { return ([], "Grok billing could not be read."); }
    }

    private static async Task<(JsonDocument? Reply, string Failure)> GrokBillingAsync(string token, string query)
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, "https://cli-chat-proxy.grok.com/v1/billing" + query);
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
        using var response = await Http.SendAsync(request);
        if ((int)response.StatusCode is 401 or 403) { return (null, "Grok sign-in was refused. Run: grok login --oauth"); }
        if (!response.IsSuccessStatusCode) { return (null, $"Grok billing returned HTTP {(int)response.StatusCode}."); }
        return (JsonDocument.Parse(await response.Content.ReadAsStringAsync()), "");
    }

    /// <summary>The current credit period's usage, or null when this reply does not carry one.</summary>
    internal static Snapshot? ParseGrokCredits(JsonElement root, DateTimeOffset now)
    {
        if (root.ValueKind != JsonValueKind.Object
            || !root.TryGetProperty("config", out var config) || config.ValueKind != JsonValueKind.Object
            || !config.TryGetProperty("creditUsagePercent", out var u) || u.ValueKind != JsonValueKind.Number
            || !u.TryGetDouble(out var used) || !double.IsFinite(used) || used < 0
            || !config.TryGetProperty("currentPeriod", out var period) || period.ValueKind != JsonValueKind.Object
            || !period.TryGetProperty("start", out var s) || s.ValueKind != JsonValueKind.String || !DateTimeOffset.TryParse(s.GetString(), out var start)
            || !period.TryGetProperty("end", out var e) || e.ValueKind != JsonValueKind.String || !DateTimeOffset.TryParse(e.GetString(), out var end)
            || end <= start) { return null; }
        used = Math.Min(used, 100);
        return new Snapshot("grok", now, end, used, 100 - used, Math.Round((end - start).TotalMinutes));
    }

    internal static (List<Snapshot> Snapshots, string Status) ParseGrokMonthly(JsonElement root, DateTimeOffset now)
    {
        try
        {
            var config = root.GetProperty("config");
            var limit = config.GetProperty("monthlyLimit").GetProperty("val").GetDouble();
            var used = config.GetProperty("used").GetProperty("val").GetDouble();
            if (limit <= 0) { return ([], "This Grok account reports no monthly allowance."); }
            var percent = Math.Clamp(used / limit * 100, 0, 100);
            var end = DateTimeOffset.Parse(config.GetProperty("billingPeriodEnd").GetString()!);
            var start = DateTimeOffset.Parse(config.GetProperty("billingPeriodStart").GetString()!);
            return ([new Snapshot("grok", now, end, percent, 100 - percent, (end - start).TotalMinutes)], "ok");
        }
        catch (Exception exception) when (exception is KeyNotFoundException or FormatException or InvalidOperationException or ArgumentNullException) { return ([], "Grok billing could not be read."); }
    }

    /// <summary>Uses the official `agy usage --json` command, as the Mac app does. One reading per
    /// window: the model group with the least remaining.</summary>
    internal static async Task<(List<Snapshot> Snapshots, string Status)> FetchGeminiAsync()
    {
        var cli = ResolveAntigravity();
        if (cli is null) { return ([], "Install the Antigravity CLI and sign in to check Gemini quota."); }
        // Confirm the subcommand exists first, so an older CLI never receives "usage" as a model prompt.
        var help = await RunAsync(cli, 5, "usage", "--help");
        if (help is null || !help.Contains("Show account quota usage")) { return ([], "Update the Antigravity CLI to check Gemini quota."); }
        var output = await RunAsync(cli, 20, "--log-file", "NUL", "usage", "--json");
        if (output is null) { return ([], "Gemini quota could not be read. Check you are signed in to the Antigravity CLI."); }
        try
        {
            using var document = JsonDocument.Parse(output);
            var root = document.RootElement;
            if (root.GetProperty("status").GetString() != "SUCCESS" || root.GetProperty("num_turns").GetInt32() != 0) { return ([], "Gemini quota reply was not a quota report."); }
            var now = DateTimeOffset.UtcNow;
            var buckets = root.GetProperty("command").GetProperty("data").GetProperty("groups").EnumerateArray()
                .SelectMany(group => group.GetProperty("buckets").EnumerateArray())
                .Select(bucket => (
                    Window: bucket.GetProperty("window").GetString(),
                    Remaining: bucket.TryGetProperty("remaining_fraction", out var f) && f.ValueKind == JsonValueKind.Number ? f.GetDouble() : -1,
                    Reset: bucket.TryGetProperty("reset_time", out var r) && r.ValueKind == JsonValueKind.String && DateTimeOffset.TryParse(r.GetString(), out var parsed) ? parsed : (DateTimeOffset?)null))
                .Where(b => b.Remaining is >= 0 and <= 1 && b.Reset is { } reset && reset > now)
                .ToList();
            var snapshots = new List<Snapshot>();
            foreach (var (window, minutes) in new[] { ("5h", 300d), ("weekly", 10_080d) })
            {
                var matching = buckets.Where(b => b.Window == window).OrderBy(b => b.Remaining).ThenBy(b => b.Reset is null).ToList();
                if (matching.Count == 0) { continue; }
                var lowest = matching[0];
                var used = (1 - lowest.Remaining) * 100;
                snapshots.Add(new Snapshot("gemini", now, lowest.Reset!.Value, used, 100 - used, minutes));
            }
            return snapshots.Count == 0 ? ([], "Antigravity reported no quota for this account.") : (snapshots, "ok");
        }
        catch (Exception exception) when (exception is JsonException or KeyNotFoundException or InvalidOperationException or FormatException) { return ([], "Gemini quota reply was unreadable."); }
    }

    private static string? ResolveAntigravity()
    {
        var folders = (Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator).Where(f => f.Length > 0).ToList();
        // winget updates PATH only for new sessions, so also look where it installs.
        var packages = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Microsoft", "WinGet", "Packages");
        if (Directory.Exists(packages)) { folders.AddRange(Directory.GetDirectories(packages, "Google.AntigravityCLI_*")); }
        return folders.Select(f => Path.Combine(f, "agy.exe")).FirstOrDefault(File.Exists);
    }

    /// <summary>Standard output and error of a successful run, or null on failure or timeout.</summary>
    private static Task<string?> RunAsync(string file, int timeoutSeconds, params string[] arguments) => RunAsync(Command(file, arguments), timeoutSeconds);

    internal static ProcessStartInfo Command(string file, params string[] arguments)
    {
        var start = CliLaunch.Create(file, arguments);
        start.UseShellExecute = false;
        start.CreateNoWindow = true;
        start.RedirectStandardInput = true;
        start.RedirectStandardOutput = true;
        start.RedirectStandardError = true;
        start.WorkingDirectory = AppContext.BaseDirectory;
        return start;
    }

    internal static async Task<string?> RunAsync(ProcessStartInfo start, int timeoutSeconds)
    {
        try
        {
            using var process = Process.Start(start)!;
            process.StandardInput.Close();
            using var cancellation = new CancellationTokenSource(TimeSpan.FromSeconds(timeoutSeconds));
            var output = process.StandardOutput.ReadToEndAsync(cancellation.Token);
            var error = process.StandardError.ReadToEndAsync(cancellation.Token);
            try { await process.WaitForExitAsync(cancellation.Token); var text = await output; var rest = await error; return process.ExitCode == 0 ? text + (start.ArgumentList.Contains("--help") ? rest : "") : null; }
            catch (OperationCanceledException) { process.Kill(entireProcessTree: true); return null; }
        }
        catch (Exception exception) when (exception is System.ComponentModel.Win32Exception or IOException or InvalidOperationException) { return null; }
    }

    internal static void AppendReport(string path, List<Snapshot> snapshots)
    {
        var windows = snapshots.Select(snapshot => snapshot.WindowDurationMins).Distinct().ToArray();
        var options = new JsonSerializerOptions { PropertyNamingPolicy = JsonNamingPolicy.CamelCase };
        QuotaHistoryFile.Append(path, snapshots.Select(snapshot =>
            JsonSerializer.Serialize(snapshot with { ReportedWindows = windows }, options)));
    }
}
