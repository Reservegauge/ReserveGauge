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
    /// false when there is no Claude Code to ask.</summary>
    internal static async Task<(string? Token, string Problem)> TokenAsync(string credentials, Func<Task<bool>> renew, DateTimeOffset now)
    {
        if (!File.Exists(credentials)) { return (null, "Claude Code is not signed in."); }
        if (Read(credentials, now, out var readable) is { } current) { return (current, ""); }
        if (!readable) { return (null, "Claude credential was unreadable."); }
        const string signInAgain = "Claude sign-in could not be renewed. Run claude auth login once.";
        if (now - lastAttempt < RetryAfter) { return (null, signInAgain); }
        lastAttempt = now;
        if (!await renew()) { return (null, "Install Claude Code so ReserveGauge can keep the sign-in fresh."); }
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
        catch (Exception exception) when (exception is JsonException or KeyNotFoundException or InvalidOperationException or IOException or FormatException) { readable = false; return null; }
    }

    internal static async Task<bool> RenewWithClaudeCodeAsync()
    {
        if (Resolve() is not { } cli) { return false; }
        // /usage is answered by Claude Code itself. No user settings, hooks, MCP servers or saved session.
        await ProviderFetcher.RunAsync(Isolated(ProviderFetcher.Command(cli, "-p", "/usage", "--output-format", "json", "--no-session-persistence", "--strict-mcp-config", "--setting-sources", "")), 60);
        return true;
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
