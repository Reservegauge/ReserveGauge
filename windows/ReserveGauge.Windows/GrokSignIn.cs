using System.Globalization;
using System.IO;
using System.Text.Json;

namespace ReserveGauge.Windows;

/// <summary>Grok's access token lasts a few hours and the Grok CLI renews it. When it has run out,
/// ReserveGauge asks the CLI to list its models, which renews the token without a model call.
/// ReserveGauge never refreshes or writes the credential itself.</summary>
internal static class GrokSignIn
{
    internal static readonly TimeSpan RetryAfter = TimeSpan.FromMinutes(5);
    private static DateTimeOffset lastAttempt = DateTimeOffset.MinValue;

    /// <summary>A usable access token, or null with the reason to show. Renewal counts only when the
    /// credential file then holds a current token, whatever the command printed.</summary>
    internal static async Task<(string? Token, string Problem)> TokenAsync(string credentials, Func<Task<bool>> renew, DateTimeOffset now)
    {
        if (!File.Exists(credentials)) { return (null, "Grok is not signed in. Run: grok login --oauth"); }
        if (Read(credentials, now, out var readable) is { } current) { return (current, ""); }
        if (!readable) { return (null, "Grok credential was unreadable."); }
        const string signInAgain = "Grok sign-in could not be renewed. Run: grok login --oauth";
        if (now - lastAttempt < RetryAfter) { return (null, signInAgain); }
        lastAttempt = now;
        if (!await renew()) { return (null, signInAgain); }
        return Read(credentials, now, out _) is { } renewed ? (renewed, "") : (null, signInAgain);
    }

    internal static void ForgetAttempts() => lastAttempt = DateTimeOffset.MinValue;

    private static string? Read(string credentials, DateTimeOffset now, out bool readable)
    {
        readable = false;
        try
        {
            using var document = JsonDocument.Parse(File.ReadAllText(credentials));
            foreach (var entry in document.RootElement.EnumerateObject())
            {
                if (entry.Value.ValueKind != JsonValueKind.Object || !entry.Value.TryGetProperty("key", out var key) || key.GetString() is not { Length: > 0 } token) { continue; }
                readable = true;
                var expired = entry.Value.TryGetProperty("expires_at", out var e) && e.ValueKind == JsonValueKind.String
                    && DateTimeOffset.TryParse(e.GetString(), CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var expires)
                    && expires <= now.AddSeconds(60);
                return expired ? null : token;
            }
        }
        catch (Exception exception) when (exception is JsonException or InvalidOperationException or IOException) { }
        return null;
    }

    internal static async Task<bool> RenewWithGrokAsync() =>
        Resolve() is { } cli && await ProviderFetcher.RunAsync(ProviderFetcher.Command(cli, "models"), 60) is not null;

    private static string? Resolve()
    {
        var folders = (Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator).Where(f => f.Length > 0).ToList();
        // The native installer, npm and winget, in case PATH is older than the install.
        folders.Add(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".grok", "bin"));
        folders.Add(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "npm"));
        var packages = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Microsoft", "WinGet", "Packages");
        if (Directory.Exists(packages)) { folders.AddRange(Directory.GetDirectories(packages, "xAI.GrokBuild_*")); }
        return folders.SelectMany(f => new[] { Path.Combine(f, "grok.exe"), Path.Combine(f, "grok.cmd") }).FirstOrDefault(File.Exists);
    }
}
