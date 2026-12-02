using System.Diagnostics;
using System.Globalization;
using ReserveGauge.Windows;
using System.Text.Json;
using System.Text.Json.Serialization;

return await ProbeProgram.RunAsync(args);

public static class ProbeProgram
{
    private const int AppServerTimeoutSeconds = 25;
    private static readonly JsonSerializerOptions JsonOptions = new() { PropertyNamingPolicy = JsonNamingPolicy.CamelCase };

    public static async Task<int> RunAsync(string[] args)
    {
        try
        {
            var options = ProbeOptions.Parse(args);
            var snapshots = options.FixturePath is null
                ? await CodexAppServer.ReadSnapshotsAsync()
                : Fixture.ReadSnapshots(options.FixturePath);

            if (snapshots.Count == 0)
            {
                Console.Error.WriteLine("No valid Codex rate-limit windows were received.");
                return 2;
            }

            var lines = snapshots.Select(snapshot => JsonSerializer.Serialize(snapshot, JsonOptions)).ToArray();
            if (options.OutputPath is null)
            {
                foreach (var line in lines) { Console.WriteLine(line); }
            }
            else
            {
                QuotaHistoryFile.Append(options.OutputPath, lines);
                Console.WriteLine($"Wrote {snapshots.Count} redacted Codex snapshot(s).");
            }
            return 0;
        }
        catch (OperationCanceledException)
        {
            Console.Error.WriteLine("Codex app-server did not return rate limits before the timeout.");
            return 3;
        }
        catch (InvalidOperationException exception)
        {
            Console.Error.WriteLine(exception.Message);
            return 4;
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException)
        {
            Console.Error.WriteLine("Codex quota history could not be accessed.");
            return 6;
        }
        catch (JsonException)
        {
            Console.Error.WriteLine("Codex returned an unreadable rate-limit payload.");
            return 5;
        }
    }

    private sealed record ProbeOptions(string? OutputPath, string? FixturePath)
    {
        internal static ProbeOptions Parse(string[] args)
        {
            string? output = null;
            string? fixture = null;

            for (var index = 0; index < args.Length; index++)
            {
                switch (args[index])
                {
                    case "--output" when index + 1 < args.Length:
                        output = args[++index];
                        break;
                    case "--fixture" when index + 1 < args.Length && !args[index + 1].StartsWith("--", StringComparison.Ordinal):
                        fixture = args[++index];
                        break;
                    case "--fixture":
                        fixture = Path.Combine(AppContext.BaseDirectory, "fixtures", "rate-limits.json");
                        break;
                    default:
                        throw new InvalidOperationException("Usage: --output <path> [--fixture [path]]");
                }
            }

            if (fixture is null)
            {
                output ??= Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                    "ReserveGauge", "snapshots.ndjson");
            }
            return new ProbeOptions(output is null ? null : Path.GetFullPath(output), fixture is null ? null : Path.GetFullPath(fixture));
        }
    }

    private static class Fixture
    {
        internal static List<UsageSnapshot> ReadSnapshots(string path)
        {
            if (!File.Exists(path))
            {
                throw new InvalidOperationException("Fixture file was not found.");
            }

            using var document = JsonDocument.Parse(File.ReadAllText(path));
            return CodexRateLimits.Parse(document.RootElement);
        }
    }

    private static class CodexAppServer
    {
        internal static async Task<List<UsageSnapshot>> ReadSnapshotsAsync()
        {
            var start = CliLaunch.Create(ResolveCodex(), "app-server");
            start.RedirectStandardInput = true;
            start.RedirectStandardOutput = true;
            start.RedirectStandardError = true;
            start.UseShellExecute = false;
            start.CreateNoWindow = true;
            using var process = new Process { StartInfo = start };

            try
            {
                if (!process.Start())
                {
                    throw new InvalidOperationException("Codex app-server could not be started.");
                }
            }
            catch (System.ComponentModel.Win32Exception)
            {
                throw new InvalidOperationException("Codex was not found in PATH.");
            }

            using var cancellation = new CancellationTokenSource(TimeSpan.FromSeconds(AppServerTimeoutSeconds));
            _ = process.StandardError.ReadToEndAsync(cancellation.Token); // Never print server diagnostics: they can contain account data.

            await SendAsync(process, new { id = 1, method = "initialize", @params = new { clientInfo = new { name = "ReserveGauge Windows", version = "0.1" } } });
            try
            {
                while (await process.StandardOutput.ReadLineAsync(cancellation.Token) is { } line)
                {
                    using var document = JsonDocument.Parse(line);
                    var root = document.RootElement;
                    if (root.ValueKind != JsonValueKind.Object)
                    {
                        continue;
                    }
                    if (IsResponse(root, 1))
                    {
                        await SendAsync(process, new { method = "initialized", @params = new { } });
                        await SendAsync(process, new { id = 2, method = "account/rateLimits/read", @params = new { } });
                        continue;
                    }

                    if (IsResponse(root, 2) && root.TryGetProperty("result", out var result))
                    {
                        var snapshots = CodexRateLimits.Parse(result);
                        if (snapshots.Count > 0)
                        {
                            return snapshots;
                        }
                        continue;
                    }
                }
            }
            finally
            {
                if (!process.HasExited)
                {
                    process.Kill(entireProcessTree: true);
                }
            }

            throw new InvalidOperationException("Codex app-server exited without rate limits.");
        }

        // The CLI is codex.exe, or codex.cmd when installed with npm. The Codex desktop app adds no
        // PATH entry but keeps a copy of the CLI under ~/.codex.
        private static string ResolveCodex()
        {
            var folders = (Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator).Where(folder => folder.Length > 0).ToList();
            var onPath = folders.SelectMany(folder => new[] { Path.Combine(folder, "codex.exe"), Path.Combine(folder, "codex.cmd") }).FirstOrDefault(File.Exists);
            var bundled = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".codex", "plugins", ".plugin-appserver", "codex.exe");
            return onPath ?? (File.Exists(bundled) ? bundled : "codex");
        }

        private static bool IsResponse(JsonElement root, int id) => root.TryGetProperty("id", out var responseId) && responseId.ValueKind == JsonValueKind.Number && responseId.GetInt32() == id;

        private static async Task SendAsync(Process process, object message)
        {
            await process.StandardInput.WriteLineAsync(JsonSerializer.Serialize(message, JsonOptions));
            await process.StandardInput.FlushAsync();
        }
    }

    private static class CodexRateLimits
    {
        internal static List<UsageSnapshot> Parse(JsonElement root)
        {
            if (root.ValueKind != JsonValueKind.Object)
            {
                return [];
            }

            var now = DateTimeOffset.UtcNow;
            if (root.TryGetProperty("rateLimits", out var top))
            {
                var primary = ParseAccountBucket(top, now);
                if (primary.Count > 0) { return primary; }
            }
            if (root.TryGetProperty("rateLimitsByLimitId", out var byLimit)
                && byLimit.ValueKind == JsonValueKind.Object
                && byLimit.TryGetProperty("codex", out var account))
            {
                return ParseAccountBucket(account, now);
            }
            return ParseAccountBucket(root, now);
        }

        private static List<UsageSnapshot> ParseAccountBucket(JsonElement bucket, DateTimeOffset now)
        {
            if (bucket.ValueKind != JsonValueKind.Object) { return []; }
            if (bucket.TryGetProperty("limitId", out var id) && id.ValueKind == JsonValueKind.String
                && !id.ValueEquals("codex")) { return []; }

            var snapshots = new List<UsageSnapshot>();
            if (!AddWindow(bucket, "primary", now, snapshots) || !AddWindow(bucket, "secondary", now, snapshots))
            {
                return [];
            }
            var windows = snapshots.Select(snapshot => snapshot.WindowDurationMins).Distinct().ToArray();
            return snapshots.Select(snapshot => snapshot with { ReportedWindows = windows }).ToList();
        }

        private static bool AddWindow(JsonElement bucket, string name, DateTimeOffset now, List<UsageSnapshot> snapshots)
        {
            if (!bucket.TryGetProperty(name, out var window) || window.ValueKind == JsonValueKind.Null) { return true; }
            if (window.ValueKind != JsonValueKind.Object
                || !window.TryGetProperty("usedPercent", out var usedValue)
                || usedValue.ValueKind != JsonValueKind.Number
                || !usedValue.TryGetDouble(out var used)
                || !double.IsFinite(used) || used is < 0 or > 100
                || !window.TryGetProperty("resetsAt", out var resetValue)
                || !TryReadTimestamp(resetValue, out var resetAt))
            {
                return false;
            }

            var duration = window.TryGetProperty("windowDurationMins", out var durationValue)
                && durationValue.ValueKind == JsonValueKind.Number
                && durationValue.TryGetDouble(out var parsedDuration)
                ? parsedDuration
                : 0;
            if (!double.IsFinite(duration) || duration <= 0)
            {
                return false;
            }

            snapshots.Add(new UsageSnapshot(
                Provider: "codex",
                Timestamp: now,
                WindowKind: duration <= 720 ? "fiveHour" : duration <= 20_160 ? "sevenDay" : "unknown",
                UsedPercent: used,
                RemainingPercent: Math.Max(0, 100 - used),
                ResetAt: resetAt,
                WindowDurationMins: duration,
                Source: "codex.app-server",
                SourceConfidence: "high"));
            return true;
        }

        private static bool TryReadTimestamp(JsonElement value, out DateTimeOffset timestamp)
        {
            timestamp = default;
            if (value.ValueKind == JsonValueKind.Number && value.TryGetInt64(out var raw))
            {
                try
                {
                    timestamp = raw > 5_000_000_000 ? DateTimeOffset.FromUnixTimeMilliseconds(raw) : DateTimeOffset.FromUnixTimeSeconds(raw);
                    return true;
                }
                catch (ArgumentOutOfRangeException) { return false; }
            }

            return value.ValueKind == JsonValueKind.String && DateTimeOffset.TryParse(value.GetString(), CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out timestamp);
        }
    }

    private sealed record UsageSnapshot(
        string Provider,
        DateTimeOffset Timestamp,
        string WindowKind,
        double UsedPercent,
        double RemainingPercent,
        DateTimeOffset ResetAt,
        double WindowDurationMins,
        string Source,
        string SourceConfidence)
    {
        public double[] ReportedWindows { get; init; } = [];

        [JsonPropertyName("id")]
        public Guid Id { get; init; } = Guid.NewGuid();
    }
}
