using System.Drawing;
using System.IO;
using ReserveGauge.Windows;
using System.Text.Json;

// Dependency-free checks. Run: dotnet run --project windows/ReserveGauge.Tests
var failures = 0;
void Check(string name, bool passed) { Console.WriteLine($"{(passed ? "pass" : "FAIL")}  {name}"); if (!passed) { failures++; } }

var now = new DateTimeOffset(2026, 12, 2, 12, 0, 0, TimeSpan.Zero);
var reset = now.AddDays(5);
Snapshot At(double minutesAgo, double used, DateTimeOffset? resets = null, double window = 10_080) =>
    new("codex", now.AddMinutes(-minutesAgo), resets ?? reset, used, 100 - used, window);

Check("a one-minute percentage tick is not a forecast", Forecast.Assess([At(1, 24), At(0, 25)]).Status == PaceStatus.NoData);
var steady = Forecast.Assess([At(1_200, 20), At(0, 22)]);
Check("slow burn over 20 hours is safe", steady.Status == PaceStatus.Safe && steady.ProjectedUsed is > 33 and < 35);
Check("fast burn projects running out", Forecast.Assess([At(60, 40), At(0, 50)]) is { Status: PaceStatus.Risky, HoursToLimit: > 4.9 and < 5.1 });
// 50% used burning 10% an hour: out in 5 hours, 115 hours before a reset 5 days away.
Check("the run-out line says how early", Forecast.RunOut(QuotaWindow.For("codex", [At(60, 40), At(0, 50)], now)[0]) is { } early && early.EndsWith("· 4d 19h early", StringComparison.Ordinal));
Check("no run-out line when the quota lasts", Forecast.RunOut(QuotaWindow.For("codex", [At(1_200, 20), At(0, 22)], now)[0]) is null);
Check("readings from the previous quota window are ignored", Forecast.Assess([At(60, 90, now.AddMinutes(-30)), At(0, 2)]).Status == PaceStatus.NoData);
Check("an exhausted quota is limited", Forecast.Assess([At(0, 100)]).Status == PaceStatus.Limited);
Check("a window the provider stopped reporting is dropped", QuotaWindow.For("codex", [At(600, 5, window: 300), At(0, 25)], now).Count == 1);

Check("an expired exhausted reading does not reach the taskbar or dashboard",
    QuotaWindow.For("codex", [At(1, 100, now, 300)], now).Count == 0);
var session = At(1, 90, now.AddHours(2), 300);
var weekly = At(0, 25) with { ReportedWindows = [10_080] };
Check("a complete weekly-only report removes five-hour quota immediately",
    QuotaWindow.For("codex", [session, weekly], now).Single().Latest.WindowDurationMins == 10_080);
var restoredSession = session with { Timestamp = now.AddSeconds(1), ReportedWindows = [300, 10_080] };
Check("a new complete report can restore five-hour quota",
    QuotaWindow.For("codex", [session, weekly, restoredSession], now.AddSeconds(1)).Count == 2);

using var claudeWeekly = JsonDocument.Parse("""{"five_hour":null,"seven_day":{"utilization":20,"resets_at":"2030-01-01T00:00:00Z"}}""");
using var claudeBroken = JsonDocument.Parse("""{"five_hour":{"utilization":null},"seven_day":{"utilization":20,"resets_at":"2030-01-01T00:00:00Z"}}""");
Check("Claude weekly-only and malformed-window responses are distinct",
    ProviderFetcher.ParseClaudeUsage(claudeWeekly.RootElement, now).Single().WindowDurationMins == 10_080
    && ProviderFetcher.ParseClaudeUsage(claudeBroken.RootElement, now).Count == 0);
// The provider reports a window nobody has started as nothing used with no reset time.
using var claudeIdle = JsonDocument.Parse("""{"five_hour":{"utilization":0,"resets_at":null},"seven_day":{"utilization":20,"resets_at":"2030-01-01T00:00:00Z"}}""");
using var claudeUsedNoReset = JsonDocument.Parse("""{"five_hour":{"utilization":5,"resets_at":null},"seven_day":{"utilization":20,"resets_at":"2030-01-01T00:00:00Z"}}""");
Check("an idle Claude five-hour window keeps the weekly quota",
    ProviderFetcher.ParseClaudeUsage(claudeIdle.RootElement, now) is [{ WindowDurationMins: 10_080, IdleWindows: [300] }]);
Check("used Claude quota with no reset time is still rejected",
    ProviderFetcher.ParseClaudeUsage(claudeUsedNoReset.RootElement, now).Count == 0);
Check("Claude renewal accepts a successful zero-turn report only",
    ClaudeSignIn.IsUsageReport("""{"is_error":false,"num_turns":0}""")
    && !ClaudeSignIn.IsUsageReport("""{"is_error":false,"num_turns":1}""")
    && !ClaudeSignIn.IsUsageReport("""{"is_error":true,"num_turns":0}""")
    && !ClaudeSignIn.IsUsageReport("{}"));

var folder = Directory.CreateTempSubdirectory("reservegauge-tests-").FullName;
try
{
    var history = Path.Combine(folder, "snapshots.ndjson");
    static string Line(Snapshot s) => $$"""{"provider":"{{s.Provider}}","timestamp":"{{s.Timestamp:O}}","resetAt":"{{s.ResetAt:O}}","usedPercent":{{s.UsedPercent}},"remainingPercent":{{s.RemainingPercent}},"windowDurationMins":{{s.WindowDurationMins}}}""";
    File.WriteAllLines(history, [Line(At(20 * 1440, 1)), Line(At(5 * 1440 + 20, 2)), Line(At(5 * 1440 + 10, 3)), "not json", "[]", Line(At(2, 4)), Line(At(1, 5))]);
    History.Compact(history, now, whenLargerThan: 0);
    var kept = SnapshotReader.Read(history).Select(s => s.UsedPercent).ToArray();
    Check("history keeps recent readings, one an hour when older, nothing past two weeks", kept.SequenceEqual([3d, 4d, 5d]));

    var cached = SnapshotReader.Read(history);
    using (var lease = QuotaHistoryFile.TryLock(history) ?? throw new IOException("Fixture lock unavailable."))
    {
        History.Compact(history, now.AddDays(30), whenLargerThan: 0);
        Check("a busy history reader returns the last complete snapshot",
            ReferenceEquals(SnapshotReader.Read(history, cached), cached));
    }
    Check("compaction skips a busy writer without deleting rows", SnapshotReader.Read(history).Count == 3);
    File.AppendAllText(history, "{unfinished");
    History.Compact(history, now.AddDays(30), whenLargerThan: 0);
    Check("compaction preserves a partial final record", File.ReadAllText(history).EndsWith("{unfinished"));
    ProviderFetcher.AppendReport(history, [weekly]);
    Check("the next report is readable after a partial append", SnapshotReader.Read(history).Count == 4);
    var idlePath = Path.Combine(folder, "idle.ndjson");
    ProviderFetcher.AppendReport(idlePath, ProviderFetcher.ParseClaudeUsage(claudeIdle.RootElement, now));
    Check("an idle window is remembered with its report",
        QuotaWindow.For("claude", SnapshotReader.Read(idlePath), now) is [{ Latest.IdleWindows: [300] }]);
    Check("a complete report survives the history format",
        SnapshotReader.Read(history).Last().ReportedWindows?.SequenceEqual([10_080d]) == true);
    if (OperatingSystem.IsWindows())
    {
        var shim = Path.Combine(folder, "fixture launcher.cmd");
        File.WriteAllText(shim, "@echo off\r\necho %~1\r\n");
        Check("native process wrapper launches an npm-style command shim",
            (await ProviderFetcher.RunAsync(ProviderFetcher.Command(shim, "shim-ok"), 5))?.Trim() == "shim-ok");
    }

    var bridgeHistory = Path.Combine(folder, "bridge.ndjson");
    string BridgeLine(double minutesAgo, bool locked) => Line(At(minutesAgo, 30) with { Provider = "claude" })[..^1]
        + (locked ? ",\"historyLock\":1" : "") + ",\"source\":\"claude.statusline\"}";
    File.WriteAllLines(bridgeHistory, [BridgeLine(21 * 1440, false)]);
    History.Compact(bridgeHistory, now, whenLargerThan: 0);
    Check("history compaction waits for an older bridge to upgrade", SnapshotReader.Read(bridgeHistory).Count == 1);
    QuotaHistoryFile.Append(bridgeHistory, [BridgeLine(1, true)]);
    History.Compact(bridgeHistory, now, whenLargerThan: 0);
    Check("history compaction resumes after a coordinated bridge reading",
        SnapshotReader.Read(bridgeHistory).Single().BridgeUsesLock == true);

    var settings = Path.Combine(folder, "settings.json");
    File.WriteAllText(settings, "{ damaged");
    Check("a damaged settings file falls back to defaults", AppSettings.Load(settings) is { ShowRemaining: true } d && d.For("grok") is { Enabled: true, OnStrip: true });
    var chosen = new AppSettings { ShowRemaining = false };
    chosen.For("grok").OnStrip = false;
    Check("settings survive a save and reload", chosen.Save(settings) && AppSettings.Load(settings) is { ShowRemaining: false } r && !r.For("grok").OnStrip);

    var credentials = Path.Combine(folder, ".credentials.json");
    void SignedIn(string token, DateTimeOffset until) => File.WriteAllText(credentials, $$$"""{"claudeAiOauth":{"accessToken":"{{{token}}}","expiresAt":{{{until.ToUnixTimeMilliseconds()}}}}}""");
    var renewals = 0;
    Func<Task<bool>> Renewing(Action effect) => () => { renewals++; effect(); return Task.FromResult(true); };
    SignedIn("fresh", now.AddHours(1));
    Check("a current Claude token is used without launching Claude Code", await ClaudeSignIn.TokenAsync(credentials, Renewing(() => { }), now) is { Token: "fresh" } && renewals == 0);
    SignedIn("old", now.AddMinutes(-1));
    Check("an expired Claude token is renewed through Claude Code", await ClaudeSignIn.TokenAsync(credentials, Renewing(() => SignedIn("renewed", now.AddHours(8))), now) is { Token: "renewed" } && renewals == 1);
    ClaudeSignIn.ForgetAttempts(); SignedIn("old", now.AddMinutes(-1)); renewals = 0;
    var failed = await ClaudeSignIn.TokenAsync(credentials, Renewing(() => { }), now);
    var again = await ClaudeSignIn.TokenAsync(credentials, Renewing(() => { }), now.AddMinutes(1));
    Check("a failed renewal says to sign in and is not retried at once", failed.Token is null && again.Token is null && failed.Problem.Contains("claude auth login") && renewals == 1);
    var inherited = ProviderFetcher.Command("claude");
    inherited.Environment["ANTHROPIC_BASE_URL"] = "x"; inherited.Environment["CLAUDE_CODE_SESSION_ID"] = "x"; inherited.Environment["CLAUDE_CODE_GIT_BASH_PATH"] = "x";
    var clean = ClaudeSignIn.Isolated(inherited).Environment;
    Check("renewal ignores a surrounding Claude session", !clean.ContainsKey("ANTHROPIC_BASE_URL") && !clean.ContainsKey("CLAUDE_CODE_SESSION_ID") && clean.ContainsKey("CLAUDE_CODE_GIT_BASH_PATH"));
}
finally { Directory.Delete(folder, recursive: true); }

var screen = new Rectangle(0, 0, 1920, 1080);
var bar = new Rectangle(0, 1032, 1920, 48);
var size = new Size(300, 40);
Check("the strip sits just left of the tray", Taskbar.Place(screen, bar, new Rectangle(1600, 1032, 320, 48), size, false) == new Point(1292, 1036));
Check("a wider tray pushes the strip left", Taskbar.Place(screen, bar, new Rectangle(1400, 1032, 520, 48), size, false)?.X == 1092);
Check("hidden behind a full-screen app", Taskbar.Place(screen, bar, null, size, true) is null);
Check("hidden with an auto-hidden taskbar", Taskbar.Place(screen, new Rectangle(0, 1078, 1920, 48), null, size, false) is null);

Console.WriteLine(failures == 0 ? "All checks passed." : $"{failures} check(s) failed.");
return failures == 0 ? 0 : 1;
