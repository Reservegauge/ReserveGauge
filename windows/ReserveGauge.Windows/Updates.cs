using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace ReserveGauge.Windows;

/// <summary>Looks for a newer Windows preview when asked and, when told to, installs it in place: the release ZIP is
/// downloaded from GitHub, checked against the SHA-256 digest GitHub publishes for it, and swapped in beside the
/// running copy, which then restarts into the new one.</summary>
internal static partial class Updates
{
    private const string Repository = "https://github.com/Reservegauge/ReserveGauge";
    private const string Releases = "https://api.github.com/repos/Reservegauge/ReserveGauge/releases?per_page=100";
    internal const string AssetName = "ReserveGauge-Windows-preview.zip";
    internal const string AppName = "ReserveGauge.exe";
    internal const string AfterUpdate = "--after-update";
    private static readonly HttpClient Http = new() { Timeout = TimeSpan.FromSeconds(15) };
    private static readonly HttpClient Download = new() { Timeout = TimeSpan.FromMinutes(10) };

    internal static Version Current { get; } = Trim(typeof(Updates).Assembly.GetName().Version!);

    /// <summary>The release ZIP to install: its address is built from the validated tag, never taken from the reply.</summary>
    internal readonly record struct Package(string Url, string Sha256, long Size);

    internal readonly record struct Result(string Message, string? Page, Version? Newer = null, bool Latest = false, Package? Package = null);

    /// <summary>One check shared by the dashboard footer and Settings, so the two never disagree.</summary>
    internal static bool Checking { get; private set; }
    internal static bool Installing { get; private set; }
    /// <summary>Why the last install did not happen, or null.</summary>
    internal static string? InstallProblem { get; private set; }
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
            InstallProblem = null;
            Checking = false;
            Changed?.Invoke();
        });
    }

    internal static void OpenPage()
    {
        if (Last?.Page is { } page) { Process.Start(new ProcessStartInfo(page) { UseShellExecute = true })?.Dispose(); }
    }

    /// <summary>True when this copy can replace itself: it is the published ReserveGauge.exe (not a development build)
    /// and the release offers a checked ZIP.</summary>
    internal static bool CanInstall => Last?.Package is not null && Environment.ProcessPath is { } exe && IsPublishedApp(exe);

    internal static bool IsPublishedApp(string exe) => string.Equals(Path.GetFileName(exe), AppName, StringComparison.OrdinalIgnoreCase);

    /// <summary>Installs the newer version and starts it. True means the new copy is running and this one should exit.
    /// Anything that cannot be done in place falls back to the download page.</summary>
    internal static async Task<bool> InstallNowAsync()
    {
        if (Installing || Last?.Package is not { } package || Environment.ProcessPath is not { } exe || !IsPublishedApp(exe)) { OpenPage(); return false; }
        var dispatcher = System.Windows.Threading.Dispatcher.CurrentDispatcher;
        Installing = true;
        InstallProblem = null;
        Changed?.Invoke();
        var problem = await Task.Run(() => Install(package, Path.GetDirectoryName(exe)!, AppData.File("update"),
            async destination =>
            {
                using var response = await Download.GetAsync(package.Url, HttpCompletionOption.ResponseHeadersRead);
                response.EnsureSuccessStatusCode();
                await using var source = await response.Content.ReadAsStreamAsync();
                await source.CopyToAsync(destination);
            },
            Launch));
        await dispatcher.InvokeAsync(() =>
        {
            Installing = false;
            InstallProblem = problem;
            Changed?.Invoke();
        });
        return problem is null;
    }

    private static bool Launch(string exe)
    {
        try
        {
            using var process = Process.Start(new ProcessStartInfo(exe, AfterUpdate) { UseShellExecute = false, WorkingDirectory = Path.GetDirectoryName(exe)! });
            return process is not null;
        }
        catch (Exception exception) when (exception is System.ComponentModel.Win32Exception or InvalidOperationException) { return false; }
    }

    /// <summary>Downloads into <paramref name="staging"/>, checks the digest and contents, then swaps the files into
    /// <paramref name="folder"/>. Each replaced file is kept as ".old" until the new copy has started, and put back if
    /// it does not start. Returns null on success, otherwise what went wrong; the installed files are then unchanged.</summary>
    internal static async Task<string?> Install(Package package, string folder, string staging, Func<Stream, Task> download, Func<string, bool> launch)
    {
        try
        {
            if (Directory.Exists(staging)) { Directory.Delete(staging, recursive: true); }
            Directory.CreateDirectory(staging);
            var zip = Path.Combine(staging, AssetName);
            string actual;
            await using (var file = new FileStream(zip, FileMode.CreateNew, FileAccess.ReadWrite))
            {
                await download(file);
                if (file.Length != package.Size) { return "The download was incomplete."; }
                file.Position = 0;
                actual = Convert.ToHexStringLower(await SHA256.HashDataAsync(file));
            }
            if (!string.Equals(actual, package.Sha256, StringComparison.OrdinalIgnoreCase)) { return "The download did not match its published checksum, so nothing was installed."; }

            var unpacked = Path.Combine(staging, "app");
            // The ZIP holds the app and its licence files, side by side; anything in a subfolder is refused.
            using (var archive = ZipFile.OpenRead(zip))
            {
                if (archive.Entries.Any(entry => entry.FullName != entry.Name || entry.Name.Length == 0)
                    || !archive.Entries.Any(entry => string.Equals(entry.Name, AppName, StringComparison.OrdinalIgnoreCase)))
                {
                    return "The download was not a ReserveGauge release.";
                }
                archive.ExtractToDirectory(unpacked);
            }
            return Swap(unpacked, folder, launch);
        }
        catch (Exception exception) when (exception is HttpRequestException or TaskCanceledException or IOException or UnauthorizedAccessException or InvalidDataException)
        {
            return exception is HttpRequestException or TaskCanceledException ? "The download failed. Check your connection and try again." : "The update could not be written here.";
        }
        finally
        {
            try { if (Directory.Exists(staging)) { Directory.Delete(staging, recursive: true); } } catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { }
        }
    }

    private static string? Swap(string unpacked, string folder, Func<string, bool> launch)
    {
        var moved = new List<(string Target, bool HadOld)>();
        try
        {
            foreach (var source in Directory.GetFiles(unpacked))
            {
                var target = Path.Combine(folder, Path.GetFileName(source));
                var old = target + ".old";
                if (File.Exists(old)) { File.Delete(old); }
                // A running exe cannot be overwritten or deleted, but it can be renamed.
                var hadOld = File.Exists(target);
                if (hadOld) { File.Move(target, old); }
                moved.Add((target, hadOld));
                File.Move(source, target);
            }
            if (launch(Path.Combine(folder, AppName))) { return null; }
            Restore(moved);
            return "The new version could not be started, so the current one was kept.";
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException)
        {
            Restore(moved);
            return "The update could not be written here.";
        }
    }

    private static void Restore(List<(string Target, bool HadOld)> moved)
    {
        foreach (var (target, hadOld) in Enumerable.Reverse(moved))
        {
            try
            {
                if (File.Exists(target)) { File.Delete(target); }
                if (hadOld) { File.Move(target + ".old", target); }
            }
            catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { }
        }
    }

    /// <summary>Once the new copy runs, the files it replaced can go. Left for the next start if still in use.</summary>
    internal static void CleanUp(string folder)
    {
        try
        {
            foreach (var old in Directory.GetFiles(folder, "*.old")) { try { File.Delete(old); } catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { } }
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { }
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

    /// <summary>The page and download addresses are built from a validated tag, never taken from the reply. The ZIP is
    /// offered for install only when GitHub gives its SHA-256 digest and size.</summary>
    internal static Result Compare(JsonElement releases, Version current)
    {
        Version? newest = null;
        var tag = "";
        JsonElement newestRelease = default;
        foreach (var release in releases.EnumerateArray())
        {
            if (release.GetProperty("draft").GetBoolean()) { continue; }
            var name = release.GetProperty("tag_name").GetString() ?? "";
            if (WindowsTag().Match(name) is { Success: true } match && Version.TryParse(match.Groups[1].Value, out var version) && (newest is null || version > newest))
            {
                (newest, tag, newestRelease) = (version, name, release);
            }
        }
        if (newest is null) { return new("Could not check. Try again later.", null); }
        if (newest <= current) { return new("You have the latest version.", null, Latest: true); }
        return new($"Version {newest} is available.", $"{Repository}/releases/tag/{tag}", newest, Package: PackageOf(newestRelease, tag));
    }

    private static Package? PackageOf(JsonElement release, string tag)
    {
        if (!release.TryGetProperty("assets", out var assets) || assets.ValueKind != JsonValueKind.Array) { return null; }
        foreach (var asset in assets.EnumerateArray())
        {
            if (asset.ValueKind == JsonValueKind.Object
                && asset.TryGetProperty("name", out var name) && name.ValueKind == JsonValueKind.String && name.GetString() == AssetName
                && asset.TryGetProperty("digest", out var digest) && digest.ValueKind == JsonValueKind.String && Sha256Digest().Match(digest.GetString()!) is { Success: true } hash
                && asset.TryGetProperty("size", out var size) && size.ValueKind == JsonValueKind.Number && size.TryGetInt64(out var bytes) && bytes > 0)
            {
                return new Package($"{Repository}/releases/download/{tag}/{AssetName}", hash.Groups[1].Value.ToLowerInvariant(), bytes);
            }
        }
        return null;
    }

    private static Version Trim(Version version) => new(version.Major, version.Minor, version.Build);

    [GeneratedRegex(@"\Awindows-v(\d+\.\d+\.\d+)-preview\.\d+\z")]
    private static partial Regex WindowsTag();

    [GeneratedRegex(@"\Asha256:([0-9a-fA-F]{64})\z")]
    private static partial Regex Sha256Digest();
}
