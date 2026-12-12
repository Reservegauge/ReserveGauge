using System.Globalization;
using System.IO;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace ReserveGauge.Windows;

/// <summary>One saved reset grant: when it expires (null for never) and how many resets it holds.</summary>
internal sealed record BankedGrant(DateTimeOffset? ExpiresAt, int Count);

/// <summary>Saved ("banked") rate-limit resets the provider applies automatically at the next limit. Only providers
/// whose API reports them have any: Codex and Claude.</summary>
/// <param name="Grants">Soonest expiry first; grants that never expire last.</param>
internal sealed record BankedResets(int Count, IReadOnlyList<BankedGrant> Grants)
{
    internal const string Explanation = "Saved rate-limit resets. They're used automatically when you next hit your limit.";

    /// <summary>"Resets banked: 2 · expires 12 Jul 14:30, 28 Jul 09:00", in local time. Null when there are none.</summary>
    internal string? Line(TimeZoneInfo? zone = null, CultureInfo? culture = null)
    {
        if (Count <= 0) { return null; }
        var dates = Grants.Select(grant => (grant.ExpiresAt is { } at ? ResetTimes.Expiry(at, zone, culture) : "no expiry") + (grant.Count > 1 ? $" ×{grant.Count}" : "")).ToList();
        return dates.Count == 0 ? $"Resets banked: {Count}" : $"Resets banked: {Count} · expires {string.Join(", ", dates)}";
    }

    /// <summary>The Mac's CodexResetCredits: credits whose status is "available", counted by available_count when the
    /// reply gives it. Each credit is one reset; one without a readable expiry is counted but not listed.</summary>
    internal static BankedResets? ParseCodex(JsonElement root)
    {
        if (root.ValueKind != JsonValueKind.Object) { return null; }
        var available = new List<JsonElement>();
        if (root.TryGetProperty("credits", out var credits) && credits.ValueKind == JsonValueKind.Array)
        {
            available.AddRange(credits.EnumerateArray().Where(credit => credit.ValueKind == JsonValueKind.Object
                && credit.TryGetProperty("status", out var status) && status.ValueKind == JsonValueKind.String && status.GetString() == "available"));
        }
        var count = root.TryGetProperty("available_count", out var reported) && reported.ValueKind == JsonValueKind.Number && reported.TryGetInt32(out var n) && n >= 0
            ? n : available.Count;
        var grants = available
            .Select(credit => credit.TryGetProperty("expires_at", out var at) && at.ValueKind == JsonValueKind.String ? ResetTimes.ParseIso(at.GetString()) : null)
            .OfType<DateTimeOffset>().Order().Select(at => new BankedGrant(at, 1)).ToList();
        return new BankedResets(count, grants);
    }

    /// <summary>Claude's "cedar_ember" object, used only when "eligible" is true. Each grant counts its resets_left
    /// (kept only above zero) and ends at ends_at, or never when that is null. Expired grants are dropped.</summary>
    internal static BankedResets? ParseClaude(JsonElement root, DateTimeOffset now)
    {
        if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("cedar_ember", out var ember) || ember.ValueKind != JsonValueKind.Object
            || !ember.TryGetProperty("eligible", out var eligible) || eligible.ValueKind != JsonValueKind.True) { return null; }
        var grants = new List<BankedGrant>();
        if (ember.TryGetProperty("grants", out var list) && list.ValueKind == JsonValueKind.Array)
        {
            foreach (var grant in list.EnumerateArray())
            {
                if (grant.ValueKind != JsonValueKind.Object
                    || !grant.TryGetProperty("resets_left", out var left) || left.ValueKind != JsonValueKind.Number || !left.TryGetInt32(out var resets) || resets <= 0
                    || !grant.TryGetProperty("ends_at", out var ends)) { continue; }
                DateTimeOffset? endsAt = null;
                if (ends.ValueKind == JsonValueKind.String)
                {
                    if (ResetTimes.ParseIso(ends.GetString()) is not { } at || at <= now) { continue; }
                    endsAt = at;
                }
                else if (ends.ValueKind != JsonValueKind.Null) { continue; }
                grants.Add(new BankedGrant(endsAt, resets));
            }
        }
        grants = grants.OrderBy(grant => grant.ExpiresAt is null).ThenBy(grant => grant.ExpiresAt).ToList();
        return new BankedResets(grants.Sum(grant => grant.Count), grants);
    }
}

/// <summary>The latest saved resets for one provider, tied to the account they were read for, so another account's
/// resets never show. Kept in memory only.</summary>
internal sealed class BankedResetStore
{
    private string? account;
    private BankedResets? value;

    internal void Set(string? accountKey, BankedResets? resets) { account = accountKey; value = accountKey is null ? null : resets; }

    internal void Clear() { account = null; value = null; }

    /// <summary>Records one fetch. A failed fetch (no reply), or a sign-in that changed while the reply was awaited,
    /// clears what was shown rather than keeping an older or another account's resets.</summary>
    internal void Apply(string? accountBefore, string? accountAfter, BankedResets? reply, bool succeeded)
    {
        if (!succeeded || accountBefore is null || accountBefore != accountAfter) { Clear(); return; }
        Set(accountBefore, reply);
    }

    /// <summary>Null unless the account signed in now is the one they were read for.</summary>
    internal BankedResets? For(string? currentAccount)
    {
        if (currentAccount is null || currentAccount != account) { Clear(); return null; }
        return value;
    }
}

/// <summary>Fetches and holds Codex and Claude saved resets. Tokens are read locally, sent only to the provider's own
/// endpoint, and never logged or kept; the account keys hold no token.</summary>
internal static class Banked
{
    internal static readonly BankedResetStore Codex = new();
    internal static readonly BankedResetStore Claude = new();
    private static readonly HttpClient Http = new() { Timeout = TimeSpan.FromSeconds(15) };
    private static readonly string Home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
    private static string CodexHome => Environment.GetEnvironmentVariable("CODEX_HOME") is { Length: > 0 } custom ? custom : Path.Combine(Home, ".codex");

    /// <summary>The saved resets to show on a provider's card, for the account signed in now.</summary>
    internal static BankedResets? For(string provider) => provider switch
    {
        "codex" => Codex.For(CodexAccountKey()),
        "claude" => Claude.For(ClaudeAccountKey()),
        _ => null,
    };

    /// <summary>The same endpoint Codex Desktop calls, with the Codex sign-in. Any failure clears what was shown.</summary>
    internal static async Task RefreshCodexAsync()
    {
        try
        {
            if (ReadCodexAuth() is not { } auth) { Codex.Clear(); return; }
            using var request = new HttpRequestMessage(HttpMethod.Get, "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits");
            request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", auth.Token);
            if (auth.Account.Length > 0) { request.Headers.Add("ChatGPT-Account-ID", auth.Account); }
            request.Headers.Add("OpenAI-Beta", "codex-1");
            request.Headers.Add("originator", "Codex Desktop");
            using var response = await Http.SendAsync(request);
            if (!response.IsSuccessStatusCode) { Codex.Clear(); return; }
            using var document = JsonDocument.Parse(await response.Content.ReadAsStringAsync());
            // The sign-in may have changed while the reply was awaited.
            Codex.Apply(auth.Key, CodexAccountKey(), BankedResets.ParseCodex(document.RootElement), succeeded: true);
        }
        catch (Exception exception) when (exception is HttpRequestException or TaskCanceledException or JsonException or IOException or UnauthorizedAccessException or InvalidOperationException) { Codex.Clear(); }
    }

    internal static string? CodexAccountKey() => ReadCodexAuth()?.Key;

    private static (string Token, string Account, string Key)? ReadCodexAuth()
    {
        try
        {
            using var document = JsonDocument.Parse(File.ReadAllText(Path.Combine(CodexHome, "auth.json")));
            return CodexAuth(document.RootElement);
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or JsonException) { return null; }
    }

    /// <summary>As on the Mac, the account id is the key; older sign-ins without one are keyed by a hash of the token.</summary>
    internal static (string Token, string Account, string Key)? CodexAuth(JsonElement root)
    {
        if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("tokens", out var tokens) || tokens.ValueKind != JsonValueKind.Object
            || !tokens.TryGetProperty("access_token", out var access) || access.ValueKind != JsonValueKind.String || access.GetString() is not { Length: > 0 } token) { return null; }
        var account = tokens.TryGetProperty("account_id", out var id) && id.ValueKind == JsonValueKind.String ? id.GetString() ?? "" : "";
        var key = account.Length > 0 ? "account:" + account : "token:" + Convert.ToBase64String(SHA256.HashData(Encoding.UTF8.GetBytes(token)));
        return (token, account, key);
    }

    private static (long Length, DateTime Written) claudeStamp;
    private static string? claudeKey;

    /// <summary>The Claude account signed in to Claude Code, from ~/.claude.json. Reread only when that file changes.</summary>
    internal static string? ClaudeAccountKey()
    {
        var path = Environment.GetEnvironmentVariable("CLAUDE_CONFIG_DIR") is { Length: > 0 } dir ? Path.Combine(dir, ".claude.json") : Path.Combine(Home, ".claude.json");
        try
        {
            var file = new FileInfo(path);
            if (!file.Exists) { claudeStamp = default; return claudeKey = null; }
            var stamp = (file.Length, file.LastWriteTimeUtc);
            if (stamp == claudeStamp) { return claudeKey; }
            using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            using var document = JsonDocument.Parse(stream);
            claudeStamp = stamp;
            return claudeKey = ClaudeAccount(document.RootElement);
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or JsonException) { return claudeKey; }
    }

    /// <summary>"accountUuid/organizationUuid" from oauthAccount, or null when Claude Code has no account recorded.</summary>
    internal static string? ClaudeAccount(JsonElement root) =>
        root.ValueKind == JsonValueKind.Object && root.TryGetProperty("oauthAccount", out var account) && account.ValueKind == JsonValueKind.Object
        && account.TryGetProperty("accountUuid", out var id) && id.ValueKind == JsonValueKind.String && id.GetString() is { Length: > 0 } uuid
            ? uuid + "/" + (account.TryGetProperty("organizationUuid", out var org) && org.ValueKind == JsonValueKind.String ? org.GetString() : "")
            : null;
}
