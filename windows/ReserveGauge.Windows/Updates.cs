using System.Net.Http;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace ReserveGauge.Windows;

/// <summary>Looks for a newer Windows preview, only when asked. Nothing is downloaded or installed.</summary>
internal static partial class Updates
{
    private const string Releases = "https://api.github.com/repos/Reservegauge/ReserveGauge/releases?per_page=100";
    private static readonly HttpClient Http = new() { Timeout = TimeSpan.FromSeconds(15) };

    internal static Version Current { get; } = Trim(typeof(Updates).Assembly.GetName().Version!);

    internal readonly record struct Result(string Message, string? Page, Version? Newer = null, bool Latest = false);

    /// <summary>One check shared by the dashboard footer and Settings, so the two never disagree.</summary>
    internal static bool Checking { get; private set; }
    internal static Result? Last { get; private set; }
    internal static event Action? Changed;

    internal static async Task CheckNowAsync()
    {
        if (Checking) { return; }
        // The buttons listening are UI elements: report back on the thread that asked, wherever the reply lands.
        var dispatcher = System.Windows.Threading.Dispatcher.CurrentDispatcher;
        Checking = true;
        Changed?.Invoke();
        var result = await CheckAsync();
        await dispatcher.InvokeAsync(() =>
        {
            Last = result;
            Checking = false;
            Changed?.Invoke();
        });
    }

    internal static void OpenPage()
    {
        if (Last?.Page is { } page) { System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(page) { UseShellExecute = true })?.Dispose(); }
    }

    internal static async Task<Result> CheckAsync()
    {
        try
        {
            using var request = new HttpRequestMessage(HttpMethod.Get, Releases);
            request.Headers.UserAgent.ParseAdd("ReserveGauge-Windows"); // GitHub rejects requests without one.
            using var response = await Http.SendAsync(request);
            response.EnsureSuccessStatusCode();
            using var json = JsonDocument.Parse(await response.Content.ReadAsStringAsync());
            return Compare(json.RootElement, Current);
        }
        catch (Exception exception) when (exception is HttpRequestException or TaskCanceledException or JsonException or InvalidOperationException or KeyNotFoundException)
        {
            return new("Could not check. Try again later.", null);
        }
    }

    /// <summary>The page address is built from a validated tag, never taken from the reply.</summary>
    internal static Result Compare(JsonElement releases, Version current)
    {
        Version? newest = null;
        var tag = "";
        foreach (var release in releases.EnumerateArray())
        {
            if (release.GetProperty("draft").GetBoolean()) { continue; }
            var name = release.GetProperty("tag_name").GetString() ?? "";
            if (WindowsTag().Match(name) is { Success: true } match && Version.TryParse(match.Groups[1].Value, out var version) && (newest is null || version > newest))
            {
                (newest, tag) = (version, name);
            }
        }
        if (newest is null) { return new("Could not check. Try again later.", null); }
        return newest > current
            ? new($"Version {newest} is available.", $"https://github.com/Reservegauge/ReserveGauge/releases/tag/{tag}", newest)
            : new("You have the latest version.", null, Latest: true);
    }

    private static Version Trim(Version version) => new(version.Major, version.Minor, version.Build);

    [GeneratedRegex(@"\Awindows-v(\d+\.\d+\.\d+)-preview\.\d+\z")]
    private static partial Regex WindowsTag();
}
