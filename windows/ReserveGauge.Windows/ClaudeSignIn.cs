using System.Diagnostics;
using System.IO;
using System.Text.Json;

namespace ReserveGauge.Windows;

/// <summary>Claude's access token lasts a few hours, and only a signed-in Claude Code command line may
/// renew it; the Claude desktop app keeps its own sign-in. So when the token has run out, ReserveGauge
/// asks Claude Code for its usage report in the background, which renews the token without a model call.
/// ReserveGauge never refreshes or writes the credential itself.</summary>
internal static class ClaudeSignIn
{
    internal static readonly TimeSpan RetryAfter = TimeSpan.FromMinutes(5);
    private static DateTimeOffset lastAttempt = DateTimeOffset.MinValue;

    /// <summary>A usable access token, or null with the reason to show. <paramref name="renew"/> returns
    /// true only when Claude Code returns a successful zero-turn usage result.</summary>
    internal static async Task<(string? Token, string Problem)> TokenAsync(string credentials, Func<Task<bool>> renew, DateTimeOffset now)
    {
        if (!File.Exists(credentials)) { return (null, "Claude Code is not signed in."); }
        if (Read(credentials, now, out var readable) is { } current) { return (current, ""); }
        if (!readable) { return (null, "Claude credential was unreadable."); }
        const string signInAgain = "Claude sign-in could not be renewed. Run claude auth login once.";
        if (now - lastAttempt < RetryAfter) { return (null, signInAgain); }
        lastAttempt = now;
        if (!await renew()) { return (null, signInAgain); }
        return Read(credentials, now, out _) is { } renewed ? (renewed, "") : (null, signInAgain);
    }

    internal static void ForgetAttempts() => lastAttempt = DateTimeOffset.MinValue;

    private static string? Read(string credentials, DateTimeOffset now, out bool readable)
    {
        try
        {
            using var document = JsonDocument.Parse(File.ReadAllText(credentials));
            var oauth = document.RootElement.GetProperty("claudeAiOauth");
            var token = oauth.GetProperty("accessToken").GetString();
            var expires = DateTimeOffset.FromUnixTimeMilliseconds(oauth.GetProperty("expiresAt").GetInt64());
            readable = true;
            return string.IsNullOrEmpty(token) || expires <= now.AddSeconds(60) ? null : token;
        }
        catch (Exception exception) when (exception is JsonException or KeyNotFoundException or InvalidOperationException or IOException or FormatException or ArgumentOutOfRangeException) { readable = false; return null; }
    }

    internal static async Task<bool> RenewWithClaudeCodeAsync()
    {
        if (Resolve() is not { } cli) { return false; }
        // An incompatible CLI must not perform tool actions in this background process.
        var start = ProviderFetcher.Command(cli, "-p", "/usage", "--output-format", "json",
            "--no-session-persistence", "--strict-mcp-config", "--setting-sources", "", "--tools", "");
        return IsUsageReport(await ProviderFetcher.RunAsync(Isolated(start), 60));
    }

    internal static bool IsUsageReport(string? output)
    {
        if (output is null) { return false; }
        try
        {
            using var document = JsonDocument.Parse(output);
            var root = document.RootElement;
            return root.ValueKind == JsonValueKind.Object
                && root.TryGetProperty("is_error", out var error) && error.ValueKind == JsonValueKind.False
                && root.TryGetProperty("num_turns", out var turns) && turns.ValueKind == JsonValueKind.Number
                && turns.TryGetInt32(out var count) && count == 0;
        }
        catch (JsonException) { return false; }
    }

    /// <summary>Drops variables a surrounding Claude session leaves behind, which would point the command at
    /// that session's sign-in or server instead of the user's own.</summary>
    internal static ProcessStartInfo Isolated(ProcessStartInfo start)
    {
        foreach (var name in start.Environment.Keys.ToList())
        {
            if ((name.StartsWith("CLAUDE", StringComparison.OrdinalIgnoreCase) || name.StartsWith("ANTHROPIC", StringComparison.OrdinalIgnoreCase))
                && !name.Equals("CLAUDE_CODE_GIT_BASH_PATH", StringComparison.OrdinalIgnoreCase)) { start.Environment.Remove(name); }
        }
        return start;
    }

    private static string? Resolve()
    {
        var local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        var folders = (Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator).Where(f => f.Length > 0).ToList();
        // The native installer, npm and winget, in case PATH is older than the install.
        folders.Add(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".local", "bin"));
        folders.Add(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "npm"));
        var packages = Path.Combine(local, "Microsoft", "WinGet", "Packages");
        if (Directory.Exists(packages)) { folders.AddRange(Directory.GetDirectories(packages, "Anthropic.ClaudeCode_*")); }
        return folders.SelectMany(f => new[] { Path.Combine(f, "claude.exe"), Path.Combine(f, "claude.cmd") }).FirstOrDefault(File.Exists);
    }
}
