using System.Drawing;
using System.IO;
using ReserveGauge.Windows;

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
Check("the run-out line says how early", Forecast.RunOut(QuotaWindow.For("codex", [At(60, 40), At(0, 50)])[0]) is { } early && early.EndsWith("· 4d 19h early", StringComparison.Ordinal));
Check("no run-out line when the quota lasts", Forecast.RunOut(QuotaWindow.For("codex", [At(1_200, 20), At(0, 22)])[0]) is null);
Check("readings from the previous quota window are ignored", Forecast.Assess([At(60, 90, now.AddMinutes(-30)), At(0, 2)]).Status == PaceStatus.NoData);
Check("an exhausted quota is limited", Forecast.Assess([At(0, 100)]).Status == PaceStatus.Limited);
Check("a window the provider stopped reporting is dropped", QuotaWindow.For("codex", [At(600, 5, window: 300), At(0, 25)]).Count == 1);

var folder = Directory.CreateTempSubdirectory("reservegauge-tests-").FullName;
try
{
    var history = Path.Combine(folder, "snapshots.ndjson");
    static string Line(Snapshot s) => $$"""{"provider":"{{s.Provider}}","timestamp":"{{s.Timestamp:O}}","resetAt":"{{s.ResetAt:O}}","usedPercent":{{s.UsedPercent}},"remainingPercent":{{s.RemainingPercent}},"windowDurationMins":{{s.WindowDurationMins}}}""";
    File.WriteAllLines(history, [Line(At(20 * 1440, 1)), Line(At(5 * 1440 + 20, 2)), Line(At(5 * 1440 + 10, 3)), "not json", "[]", Line(At(2, 4)), Line(At(1, 5))]);
    History.Compact(history, now, whenLargerThan: 0);
    var kept = SnapshotReader.Read(history).Select(s => s.UsedPercent).ToArray();
    Check("history keeps recent readings, one an hour when older, nothing past two weeks", kept.SequenceEqual([3d, 4d, 5d]));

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
