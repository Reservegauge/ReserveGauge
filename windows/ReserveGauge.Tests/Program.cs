using System.Drawing;
using System.IO;
using ReserveGauge.Windows;
using System.Text.Json;

// Dependency-free checks. Run: dotnet run --project windows/ReserveGauge.Tests
var failures = 0;
void Check(string name, bool passed) { Console.WriteLine($"{(passed ? "pass" : "FAIL")}  {name}"); if (!passed) { failures++; } }

// Before anything reads settings or history: the suite never reads or writes the real %LOCALAPPDATA%\ReserveGauge.
var appData = Directory.CreateTempSubdirectory("rg-appdata-").FullName;
AppData.Folder = appData;

var now = new DateTimeOffset(2026, 12, 2, 12, 0, 0, TimeSpan.Zero);
var reset = now.AddDays(5);
Snapshot At(double minutesAgo, double used, DateTimeOffset? resets = null, double window = 10_080) =>
    new("codex", now.AddMinutes(-minutesAgo), resets ?? reset, used, 100 - used, window);

// The Smart forecast's shared cases, run by both the Mac and Windows suites (Fixtures/forecast).
var fixtureDirectory = new DirectoryInfo(AppContext.BaseDirectory);
while (fixtureDirectory is not null && !File.Exists(Path.Combine(fixtureDirectory.FullName, "Fixtures", "forecast", "cases.json"))) { fixtureDirectory = fixtureDirectory.Parent; }
Check("the shared forecast cases are found", fixtureDirectory is not null);
if (fixtureDirectory is not null)
{
    using var fixtures = JsonDocument.Parse(File.ReadAllText(Path.Combine(fixtureDirectory.FullName, "Fixtures", "forecast", "cases.json")));
    var fixtureNow = DateTimeOffset.Parse(fixtures.RootElement.GetProperty("now").GetString()!);
    var tolerance = fixtures.RootElement.GetProperty("tolerance").GetDouble();
    bool Near(double? actual, JsonElement expected) => expected.ValueKind == JsonValueKind.Null ? actual is null : actual is { } a && Math.Abs(a - expected.GetDouble()) <= tolerance;
    foreach (var fixture in fixtures.RootElement.GetProperty("cases").EnumerateArray())
    {
        var readings = fixture.GetProperty("readings").EnumerateArray().Select(r => new Snapshot("codex", fixtureNow.AddMinutes(-r[0].GetDouble()),
            fixtureNow.AddMinutes(r[2].GetDouble()), r[1].GetDouble(), 100 - r[1].GetDouble(), r[3].GetDouble(), LowConfidence: r[4].GetInt32() == 1)).ToList();
        var got = Forecast.Assess(readings, fixtureNow);
        var expect = fixture.GetProperty("expect");
        var caseFailures = new List<string>();
        if (!string.Equals(got.Status.ToString(), expect.GetProperty("status").GetString(), StringComparison.OrdinalIgnoreCase)) { caseFailures.Add($"status {got.Status}"); }
        if (!string.Equals(got.Basis.ToString(), expect.GetProperty("basis").GetString(), StringComparison.OrdinalIgnoreCase)) { caseFailures.Add($"basis {got.Basis}"); }
        if (expect.TryGetProperty("projectedUsed", out var projected) && !Near(got.ProjectedUsed, projected)) { caseFailures.Add($"projected {got.ProjectedUsed}"); }
        if (!Near(got.RunOut is { } runOut ? (runOut - fixtureNow).TotalHours : null, expect.GetProperty("runOutInHours"))) { caseFailures.Add($"run-out {got.RunOut}"); }
        if (expect.TryGetProperty("confidence", out var confidence) && !string.Equals(got.Confidence, confidence.GetString(), StringComparison.OrdinalIgnoreCase)) { caseFailures.Add($"confidence {got.Confidence}"); }
        if (expect.TryGetProperty("evidenceDays", out var days) && got.Evidence != $"Based on usage across {days.GetInt32()} days") { caseFailures.Add($"evidence {got.Evidence}"); }
        Check($"shared forecast case: {fixture.GetProperty("name").GetString()}{(caseFailures.Count > 0 ? " (" + string.Join(", ", caseFailures) + ")" : "")}", caseFailures.Count == 0);
    }
}
Check("fast weekly burn records hours to the limit for advice", Forecast.Assess([At(60, 40), At(0, 50)], now) is { Status: PaceStatus.Risky, HoursToLimit: > 47.99 and < 48.01 });
// 50% used in the 48 hours since the window opened: out in 48 more hours, 72 hours before a reset 5 days away.
Check("the run-out line says how early", Forecast.RunOut(QuotaWindow.For("codex", [At(60, 40), At(0, 50)], now)[0]) is { } early
    && (early.EndsWith("· 3d 0h early", StringComparison.Ordinal) || early.EndsWith("· 2d 23h early", StringComparison.Ordinal)));
Check("no run-out line when the quota lasts", Forecast.RunOut(QuotaWindow.For("codex", [At(1_200, 20), At(0, 22)], now)[0]) is null);
Check("readings from the previous quota window do not feed the pace", Forecast.Assess([At(60, 90, now.AddMinutes(-30)), At(0, 2)], now).ProjectedUsed is null);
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

// The release list mixes Mac releases with Windows previews, and versions must compare as numbers.
using var releaseList = JsonDocument.Parse("""[{"tag_name":"v1.0.133","draft":false},{"tag_name":"windows-v0.1.9-preview.1","draft":false},{"tag_name":"windows-v0.1.10-preview.1","draft":false},{"tag_name":"windows-v0.2.0-preview.1","draft":true}]""");
Check("the update check offers the newest published Windows preview",
    Updates.Compare(releaseList.RootElement, new Version(0, 1, 7)) is { Message: "Version 0.1.10 is available.", Page: "https://github.com/Reservegauge/ReserveGauge/releases/tag/windows-v0.1.10-preview.1", Latest: false } newer && newer.Newer == new Version(0, 1, 10));
Check("the newest preview is not offered an update",
    Updates.Compare(releaseList.RootElement, new Version(0, 1, 10)) is { Message: "You have the latest version.", Page: null, Newer: null, Latest: true });

// Grok accounts on unified billing report a weekly credit percentage; their monthly view reads zero allowance.
using var grokWeekly = JsonDocument.Parse("""{"config":{"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","start":"2026-11-27T20:10:29Z","end":"2026-12-04T20:10:29Z"},"creditUsagePercent":2}}""");
using var grokMonthly = JsonDocument.Parse("""{"config":{"monthlyLimit":{"val":200},"used":{"val":50},"billingPeriodStart":"2026-12-01T00:00:00Z","billingPeriodEnd":"2027-01-01T00:00:00Z"}}""");
using var grokNothing = JsonDocument.Parse("""{"config":{"monthlyLimit":{"val":0},"used":{"val":0},"billingPeriodStart":"2026-12-01T00:00:00Z","billingPeriodEnd":"2027-01-01T00:00:00Z"}}""");
Check("Grok weekly credits are read as a seven-day window",
    ProviderFetcher.ParseGrokCredits(grokWeekly.RootElement, now) is { UsedPercent: 2, RemainingPercent: 98, WindowLabel: "7d" } credit
    && credit.ResetAt == new DateTimeOffset(2026, 12, 4, 20, 10, 29, TimeSpan.Zero));
Check("a Grok reply without a credit percentage falls back to the monthly allowance",
    ProviderFetcher.ParseGrokCredits(grokMonthly.RootElement, now) is null
    && ProviderFetcher.ParseGrokMonthly(grokMonthly.RootElement, now) is { Snapshots: [{ UsedPercent: 25 }] }
    && ProviderFetcher.ParseGrokMonthly(grokNothing.RootElement, now) is { Snapshots: [], Status: "This Grok account reports no monthly allowance." });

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
    var marked = File.GetLastWriteTimeUtc(history).AddMinutes(-5);
    File.SetLastWriteTimeUtc(history, marked);
    History.Compact(history, now, whenLargerThan: 0);
    Check("a history with nothing to age out is not rewritten every refresh", File.GetLastWriteTimeUtc(history) == marked);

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
    var grokAuth = Path.Combine(folder, "grok-auth.json");
    void GrokSignedIn(string token, DateTimeOffset until) => File.WriteAllText(grokAuth, $$$"""{"https://auth.x.ai::fixture":{"key":"{{{token}}}","expires_at":"{{{until.UtcDateTime:yyyy-MM-ddTHH:mm:ss.fffffff}}}00Z"}}""");
    GrokSignIn.ForgetAttempts(); renewals = 0;
    GrokSignedIn("fresh", now.AddHours(1));
    Check("a current Grok token is used without launching Grok", await GrokSignIn.TokenAsync(grokAuth, Renewing(() => { }), now) is { Token: "fresh" } && renewals == 0);
    GrokSignedIn("old", now.AddHours(-19));
    Check("an expired Grok token is renewed through the Grok CLI", await GrokSignIn.TokenAsync(grokAuth, Renewing(() => GrokSignedIn("renewed", now.AddHours(6))), now) is { Token: "renewed" } && renewals == 1);
    GrokSignIn.ForgetAttempts(); GrokSignedIn("old", now.AddHours(-1)); renewals = 0;
    var grokFailed = await GrokSignIn.TokenAsync(grokAuth, Renewing(() => { }), now);
    var grokAgain = await GrokSignIn.TokenAsync(grokAuth, Renewing(() => { }), now.AddMinutes(1));
    Check("a failed Grok renewal says to sign in and is not retried at once", grokFailed.Token is null && grokAgain.Token is null && grokFailed.Problem.Contains("grok login") && renewals == 1);

    var inherited = ProviderFetcher.Command("claude");
    inherited.Environment["ANTHROPIC_BASE_URL"] = "x"; inherited.Environment["CLAUDE_CODE_SESSION_ID"] = "x"; inherited.Environment["CLAUDE_CODE_GIT_BASH_PATH"] = "x";
    var clean = ClaudeSignIn.Isolated(inherited).Environment;
    Check("renewal ignores a surrounding Claude session", !clean.ContainsKey("ANTHROPIC_BASE_URL") && !clean.ContainsKey("CLAUDE_CODE_SESSION_ID") && clean.ContainsKey("CLAUDE_CODE_GIT_BASH_PATH"));
}
finally { Directory.Delete(folder, recursive: true); }

var screen = new Rectangle(0, 0, 1920, 1080);
var bar = new Rectangle(0, 1032, 1920, 48);
var tray = new Rectangle(1600, 1032, 320, 48);
Size[] looks = [new(300, 40), new(150, 40)];
Spot? Fit(StripPosition position, double offset, params Rectangle[] buttons) => Taskbar.Fit(screen, bar, tray, looks, false, buttons, position, offset);
Spot? Auto(params Rectangle[] buttons) => Fit(StripPosition.Auto, 0, buttons);
Spot On(int x, int look = 0) => new(new Point(x, 1036), look, false);
Spot Above(int x) => new(new Point(x, 984), 0, true);
Check("the strip sits just left of the tray", Auto() == On(1292));
Check("a wider tray pushes the strip left", Taskbar.Fit(screen, bar, new Rectangle(1400, 1032, 520, 48), looks, false)?.At.X == 1092);
Check("hidden behind a full-screen app", Taskbar.Fit(screen, bar, null, looks, true) is null);
Check("hidden with an auto-hidden taskbar", Taskbar.Fit(screen, new Rectangle(0, 1078, 1920, 48), null, looks, false) is null);
Check("app buttons that stop short of the strip leave it on the taskbar", Auto(new Rectangle(1200, 1032, 60, 48)) == On(1292));
Check("tray buttons are not app buttons", Auto(new Rectangle(1620, 1032, 40, 48)) == On(1292));
// Centred icons with the weather widget on the left: no room by the clock, plenty in between.
Rectangle[] centred = [new(0, 1032, 140, 48), new(500, 1032, 440, 48), new(940, 1032, 440, 48), new(1380, 1032, 180, 48)];
Check("a full clock side sends the readings to the free space on the left", Auto(centred) == On(148));
Check("with less room a smaller look stays on the taskbar", Auto(new Rectangle(0, 1032, 700, 48), new Rectangle(700, 1032, 700, 48)) == On(1442, 1));
Rectangle[] packed = [new(0, 1032, 800, 48), new(800, 1032, 750, 48)];
Check("the strip never covers an app button: with no room it sits above the taskbar", Auto(packed) == Above(1612));
Check("choosing the clock side keeps them there", Fit(StripPosition.Right, 0, centred) == Above(1612));
Check("choosing the left uses the left", Fit(StripPosition.Left, 0) == On(8));
Check("choosing above leaves the taskbar alone", Fit(StripPosition.Above, 0) == Above(1612));
Check("a dragged position is kept when it is free", Fit(StripPosition.Custom, 0.25) == On(480));
Check("a drag that just clips an app slides into the space beside it", Fit(StripPosition.Custom, 0.25, new Rectangle(700, 1032, 200, 48)) == On(400));
Check("a dragged position over an app moves just above it", Fit(StripPosition.Custom, 0.25, new Rectangle(500, 1032, 600, 48)) is { Off: true, At.X: 480 });
Check("above a taskbar at the top means below it", Taskbar.Fit(screen, new Rectangle(0, 0, 1920, 48), new Rectangle(1600, 0, 320, 48), looks, false, [new Rectangle(0, 0, 800, 48), new Rectangle(800, 0, 750, 48)])?.At == new Point(1612, 56));
var onlyCodex = new[] { new Snapshot("codex", DateTimeOffset.UtcNow, DateTimeOffset.UtcNow.AddDays(1), 10, 90, 10080) };
Check("providers never read take no taskbar space", StripWindow.Shown(new AppSettings(), onlyCodex).Select(p => p.Key).SequenceEqual(["codex"]));

Check("recent daily pace names itself as the evidence", new ForecastAssessment(PaceStatus.Risky, 120, 10, Basis: ForecastBasis.RecentDailyPace).Evidence == "Based on recent daily pace");

// The backtest scores only closed, watched windows, from what was known at each checkpoint.
// A weekly window that closed a day ago, read hourly at a steady 0.5 points an hour, then the current window.
var closedReset = now.AddDays(-1);
var closedWindow = Enumerable.Range(0, 168).Select(h => new Snapshot("codex", closedReset.AddHours(-h), closedReset, (168 - h) * 0.5, 100 - (168 - h) * 0.5, 10_080)).ToList();
var currentWindow = Enumerable.Range(0, 20).Select(h => At(h * 60, 30)).ToList();
var report = ForecastBacktest.Evaluate([.. closedWindow, .. currentWindow], now);
var steadyScore = report.Scores.Single(s => s.Method == "since window opened");
Check("the backtest leaves the open window out", report.CompletedWindows == 1);
Check("a steady window is scored at 72, 24 and 6 hours with no error for its own pace",
    steadyScore.Checkpoints == 3 && steadyScore.MeanAbsoluteError < 1e-9);
Check("the full Smart forecast is scored too", report.Scores.Any(s => s.Method == "Smart (as shown)" && s.Checkpoints == 3));
var later = closedWindow.Select(r => r with { Timestamp = now.AddHours(1), UsedPercent = 99, RemainingPercent = 1 }).Take(5);
Check("readings after now cannot change the score", ForecastBacktest.Describe(ForecastBacktest.Evaluate([.. closedWindow, .. currentWindow, .. later], now)) == ForecastBacktest.Describe(report));
Check("a window not watched to within 6 hours of its reset is not scored",
    ForecastBacktest.Evaluate(closedWindow.Where(r => r.Timestamp < closedReset.AddHours(-7)).ToList(), now).Scores.Count == 0);

// The dashboard words and picks windows as the Mac popover does.
var calmSession = new QuotaWindow(At(0, 25, now.AddHours(3), 300), new ForecastAssessment(PaceStatus.Safe, 26, null));
Check("a calm, idle five-hour window adds no outlook line", DashboardWindow.Outlook(calmSession) is null);
Check("a busy five-hour window says roughly where it ends, as the Mac's single outlook line", DashboardWindow.Outlook(calmSession with { Forecast = new(PaceStatus.Safe, 60, null) }) is { } busy && busy.StartsWith("Approx. ", StringComparison.Ordinal) && busy.EndsWith(" at reset", StringComparison.Ordinal));
Check("a window with no projection leaves its warning to the pill", DashboardWindow.Outlook(calmSession with { Forecast = new(PaceStatus.Watch, null, null) }) is null);
Check("a projection past the limit with no run-out time says the limit is likely", DashboardWindow.Outlook(calmSession with { Forecast = new(PaceStatus.LimitLikely, 130, null) }) == "Limit likely before reset");

// What-ifs scale only the rest of the window's burn, as the Mac's default multipliers.
var weekAhead = new QuotaWindow(At(0, 40, now.AddDays(3)), new ForecastAssessment(PaceStatus.Watch, 80, null));
var codexTiles = Scenarios.For("codex", weekAhead, "high", false, now);
Check("Codex what-ifs offer medium, extra-high and Fast Mode from high effort", codexTiles.Select(t => t.Title).SequenceEqual(["Medium effort", "Extra-high effort", "Fast Mode on"]));
Check("lower effort lands below the current forecast and Fast Mode runs out before reset",
    codexTiles[0].ProjectedUsed is > 40 and < 80 && codexTiles[2].RunOutAt is { } fastOut && fastOut < weekAhead.Latest.ResetAt);
Check("unknown Claude effort assumes high and says so", Scenarios.For("claude", weekAhead, null, false, now) is [{ Evidence: var evidence }, ..] && evidence.Contains("Assumes high effort"));
Check("a limited window has no what-ifs", Scenarios.For("codex", weekAhead with { Forecast = new(PaceStatus.Limited, 100, null) }, "high", false, now).Count == 0);

// Recommendations merge the same advice across providers, as the Mac does.
var risky = new QuotaWindow(At(0, 70, now.AddDays(3)), new ForecastAssessment(PaceStatus.Risky, 130, 20));
var advice = Recommendations.Grouped(Recommendations.For([(ProviderInfo.All.Single(p => p.Key == "codex"), [risky]), (ProviderInfo.All.Single(p => p.Key == "claude"), [risky])], now));
Check("two providers needing the same action share one line naming both", advice is [(var who, _)] && who == $"{ProviderInfo.All.Single(p => p.Key == "codex").Name} and {ProviderInfo.All.Single(p => p.Key == "claude").Name}");

// Claude overage arrives in minor units and must never be shown in the wrong currency.
ExtraUsage? Overage(string json) { using var d = JsonDocument.Parse(json); return ExtraUsage.Parse(d.RootElement); }
Check("overage pence become pounds", Overage("""{"extra_usage":{"is_enabled":true,"used_credits":1234,"monthly_limit":5000,"currency":"GBP"}}""") is { Used: 12.34, Limit: 50 } gbp && gbp.Format(gbp.Used) == "£12.34");
Check("a placeholder currency is not shown", Overage("""{"extra_usage":{"is_enabled":true,"used_credits":10,"currency":"XXX"}}""") is null);
Check("missing spend is unknown, not zero", Overage("""{"extra_usage":{"is_enabled":true,"currency":"USD"}}""") is null);
Check("forecast confidence follows the Mac's reading thresholds", Forecast.Confidence(4) == "Low" && Forecast.Confidence(10) == "Medium" && Forecast.Confidence(24) == "High");
Check("hidden dashboard sections stay hidden and others show", new AppSettings { HiddenSections = ["trends"] } is var hidden && !hidden.Shows("trends") && hidden.Shows("forecast"));
var lastWeek = At(600, 80, reset.AddDays(-7));
var thisWeek = QuotaWindow.For("codex", [lastWeek, At(120, 10), At(0, 12)], now)[0];
Check("the chart leaves out readings from before the last reset", ForecastCard.Series(thisWeek, [lastWeek, At(120, 10), At(0, 12)]).All(s => s.ResetAt == reset));
var codexInfo = ProviderInfo.All.Single(p => p.Key == "codex");
var claudeInfo = ProviderInfo.All.Single(p => p.Key == "claude");
var calmWeek = new QuotaWindow(At(0, 20), new ForecastAssessment(PaceStatus.Safe, 40, null));
var riskySession = new QuotaWindow(At(0, 70, now.AddHours(2), 300) with { Provider = "claude" }, new ForecastAssessment(PaceStatus.Risky, 140, 1.5));
IReadOnlyList<(ProviderInfo, IReadOnlyList<QuotaWindow>)> two = [(codexInfo, [calmWeek]), (claudeInfo, [riskySession])];
Check("auto focus follows the window most at risk", ForecastCard.Pick(two, null)?.Item1.Key == "claude");
Check("a pinned window is kept", ForecastCard.Pick(two, new ForecastFocus("codex", 10_080))?.Item1.Key == "codex");
Check("a pinned window that is no longer reported falls back to auto", ForecastCard.Pick(two, new ForecastFocus("codex", 300))?.Item1.Key == "claude");
// A quick flick of two notches travels two notches, not one and a bit, and never past either end.
Check("a wheel step adds to a scroll still under way", SmoothScroll.Next(100, 60, true, -120, 3, 1000) == 148);
Check("a wheel step from rest starts where the view is", SmoothScroll.Next(100, 60, false, -120, 3, 1000) == 108);
Check("smooth scrolling stops at the top and bottom", SmoothScroll.Next(10, 10, false, 120, 3, 1000) == 0 && SmoothScroll.Next(990, 990, false, -120, 3, 1000) == 1000);
Check("smooth scrolling moves at the same speed on fast and slow displays",
    Math.Abs(SmoothScroll.Step(SmoothScroll.Step(0, 100, 1 / 120.0), 100, 1 / 120.0) - SmoothScroll.Step(0, 100, 1 / 60.0)) < 0.01);
Check("smooth scrolling lands exactly on its target", SmoothScroll.Step(99.7, 100, 1 / 60.0) == 100);
// With nothing running out, auto shows the window expected to have least left at reset, not the first listed.
var tighterWeek = new QuotaWindow(At(0, 41) with { Provider = "claude" }, new ForecastAssessment(PaceStatus.Safe, 84, null));
Check("auto focus picks the on-track window with least left at reset", ForecastCard.Pick([(codexInfo, [calmWeek]), (claudeInfo, [tighterWeek])], null)?.Item1.Key == "claude");
// As on the Mac, the window that runs out soonest leads, whatever its status label.
var laterRunOut = new QuotaWindow(At(0, 60), new ForecastAssessment(PaceStatus.LimitLikely, 160, 30));
var soonerRunOut = new QuotaWindow(At(0, 50) with { Provider = "claude" }, new ForecastAssessment(PaceStatus.Risky, 120, 3));
Check("auto focus picks the window that runs out soonest", ForecastCard.Pick([(codexInfo, [laterRunOut]), (claudeInfo, [soonerRunOut])], null)?.Item1.Key == "claude");
// Halfway through a seven-day window, even pace is 50% used.
var midWeek = At(0, 0, now.AddDays(3.5));
Check("over half used at half time is over pace", ForecastCard.Pace(midWeek with { UsedPercent = 70 }, now)?.Verdict == PaceVerdict.Over);
Check("within five points of even is on pace", ForecastCard.Pace(midWeek with { UsedPercent = 53 }, now)?.Verdict == PaceVerdict.On);
Check("a five-hour window has no pace verdict", ForecastCard.Pace(At(0, 50, now.AddHours(2), 300), now) is null);

// Agents: a transcript written within the last minute is one agent at work; Codex counts only its rollouts.
var agentRoot = Path.Combine(Path.GetTempPath(), "rg-agents-" + Guid.NewGuid().ToString("N"));
Directory.CreateDirectory(Path.Combine(agentRoot, "2026", "11", "20"));
var agentNow = DateTime.UtcNow;
void Transcript(string name, TimeSpan age) { var path = Path.Combine(agentRoot, "2026", "11", "20", name); File.WriteAllText(path, "{}"); File.SetLastWriteTimeUtc(path, agentNow - age); }
Transcript("rollout-a.jsonl", TimeSpan.FromSeconds(5));
Transcript("rollout-b.jsonl", TimeSpan.FromMinutes(10));
Transcript("history.jsonl", TimeSpan.FromSeconds(5));
Check("a resumed agent writing into an old dated folder is counted, an idle one is not", AgentScan.Active(agentRoot, "rollout-", agentNow) == 1);
Check("Codex counts only rollout transcripts", AgentScan.Active(agentRoot, "", agentNow) == 2);
Check("a missing folder counts no agents", AgentScan.Active(Path.Combine(agentRoot, "missing"), "", agentNow) == 0);
Directory.Delete(agentRoot, recursive: true);
Check("an agent that stops reads as finished, not idle", AgentScan.Next(AgentState.Working, 0) == AgentState.Finished);
Check("finished stays until the next run", AgentScan.Next(AgentState.Finished, 0) == AgentState.Finished && AgentScan.Next(AgentState.Finished, 2) == AgentState.Working);
Check("nothing seen yet stays idle", AgentScan.Next(AgentState.Idle, 0) == AgentState.Idle);

// Gemini: Antigravity (its own CLI, or run by T3 Code) logs each step to brain/<id>/.system_generated/logs/transcript.jsonl.
// Step lines are shaped like real ones; the turn is over only after a finished reply that calls no tools.
var geminiRoot = Path.Combine(Path.GetTempPath(), "rg-gemini-" + Guid.NewGuid().ToString("N"));
var geminiLogs = Path.Combine(geminiRoot, "antigravity-acp", "brain", "c0ffee", ".system_generated", "logs");
Directory.CreateDirectory(Path.Combine(geminiLogs, "chunks", "transcript"));
var geminiPath = Path.Combine(geminiLogs, "transcript.jsonl");
const string promptStep = """{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"run the benchmark"}""";
const string toolCallStep = """{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","model":"m","thinking":"t","tool_calls":[{"name":"run_command"}]}""";
const string toolRunningStep = """{"step_index":2,"source":"MODEL","type":"GENERIC","status":"RUNNING","content":"python bench.py"}""";
const string toolOutputStep = """{"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","content":"done in 94 s"}""";
const string replyStep = """{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","model":"m","content":"All finished."}""";
bool MidTurnAfter(params string[] steps) { File.WriteAllText(geminiPath, string.Join("\n", steps) + "\n"); return AgentScan.GeminiMidTurn(geminiPath); }
Check("Gemini thinking after a prompt is mid-turn", MidTurnAfter(promptStep));
Check("Gemini waiting on a long tool call is mid-turn", MidTurnAfter(promptStep, toolCallStep));
Check("Gemini with a tool still running is mid-turn", MidTurnAfter(promptStep, toolCallStep, toolRunningStep));
Check("Gemini reading a tool's output is mid-turn", MidTurnAfter(promptStep, toolCallStep, toolOutputStep));
Check("Gemini's final reply ends the turn", !MidTurnAfter(promptStep, toolCallStep, toolOutputStep, replyStep));
File.WriteAllText(geminiPath, promptStep + "\n" + toolCallStep[..40]);
Check("a Gemini step still being written is mid-turn", AgentScan.GeminiMidTurn(geminiPath));
Check("a missing Gemini transcript is not mid-turn", !AgentScan.GeminiMidTurn(Path.Combine(geminiLogs, "missing.jsonl")));
File.WriteAllText(Path.Combine(geminiLogs, "chunks", "transcript", "00000001.jsonl"), toolCallStep);
File.SetLastWriteTimeUtc(geminiPath, agentNow - TimeSpan.FromMinutes(4));
Check("a quiet Gemini conversation is found by its nested transcript only",
    AgentScan.Recent(geminiRoot, AgentScan.GeminiTranscript, agentNow, HookSessions.Quiet) is [var found] && found.Path == geminiPath);
Check("Gemini activity is watched, not quota only", AgentActivity.Watches("gemini"));
Directory.Delete(geminiRoot, recursive: true);

// Usage history: synthetic transcripts in a temporary home, read in UTC so day boundaries are fixed.
var usageRoot = Path.Combine(Path.GetTempPath(), "rg-usage-" + Guid.NewGuid().ToString("N"));
var usageNow = new DateTimeOffset(2026, 12, 3, 12, 0, 0, TimeSpan.Zero);
var usageCase = 0;
string UsageHome() => Path.Combine(usageRoot, $"case{++usageCase}");
UsageLog UsageLogAt(string home) => new(Path.Combine(home, "claude"), Path.Combine(home, "codex"), TimeZoneInfo.Utc);
void Jsonl(string path, string text, DateTimeOffset? modified = null, bool append = false)
{
    Directory.CreateDirectory(Path.GetDirectoryName(path)!);
    if (append) { File.AppendAllText(path, text); } else { File.WriteAllText(path, text); }
    File.SetLastWriteTimeUtc(path, (modified ?? usageNow.AddHours(-1)).UtcDateTime);
}
string Turn(DateTimeOffset at, long input, long output = 0, string? id = null, string? model = null) =>
    JsonSerializer.Serialize(new { type = "assistant", timestamp = at.ToString("o"), message = new { id, model, usage = new { input_tokens = input, output_tokens = output } } }) + "\n";
string CodexTurn(DateTimeOffset at, long total, long input, long cached, long output) =>
    JsonSerializer.Serialize(new { timestamp = at.ToString("o"), payload = new { type = "token_count", info = new { last_token_usage = new { total_tokens = total, input_tokens = input, cached_input_tokens = cached, output_tokens = output } } } }) + "\n";
var usageMorning = usageNow.AddHours(-2);

var resumed = UsageHome();
Jsonl(Path.Combine(resumed, "claude", "p", "a.jsonl"), Turn(usageMorning, 0, 100, "m1"));
Jsonl(Path.Combine(resumed, "claude", "p", "b.jsonl"), Turn(usageMorning.AddMinutes(5), 0, 150, "m1") + Turn(usageMorning, 50, id: "m2"));
Check("a message repeated in a resumed transcript counts once, at its largest counts",
    UsageLogAt(resumed).Read(usageNow).Providers["claude"].Last7DaysTokens[6] == 200);

var opus = UsageHome();
Jsonl(Path.Combine(opus, "claude", "p", "a.jsonl"), Turn(usageMorning, 1_000_000, model: "claude-opus-5-5"));
var unnamed = UsageHome();
Jsonl(Path.Combine(unnamed, "claude", "p", "a.jsonl"), Turn(usageMorning, 1_000_000) + Turn(usageMorning, 1_000_000, model: "claude-sonnet-5-5"));
Check("a million Opus input tokens cost $15 and Sonnet or an unnamed model $3, in pounds",
    Math.Abs(UsageLogAt(opus).Read(usageNow).TodayCostGbp - 15 * 0.79) < 1e-9
    && Math.Abs(UsageLogAt(unnamed).Read(usageNow).TodayCostGbp - 6 * 0.79) < 1e-9);

// 800 input of which 600 cached: 200 fresh at $1.25, 600 cached at $0.125, 200 output at $10 per million.
var codexHome = UsageHome();
Jsonl(Path.Combine(codexHome, "codex", "sessions", "2026", "12", "03", "rollout-a.jsonl"),
    CodexTurn(usageMorning, 1_000, 800, 600, 200) + """{"timestamp":"2026-12-03T10:00:00Z","payload":{"type":"agent_message"}}""" + "\n");
Jsonl(Path.Combine(codexHome, "codex", "archived_sessions", "rollout-b.jsonl"), CodexTurn(usageMorning, 500, 0, 0, 0));
var codexUsage = UsageLogAt(codexHome).Read(usageNow).Providers["codex"];
Check("Codex token counts are read from live and archived rollouts, with cached input priced as a cache read",
    codexUsage.Last7DaysTokens[6] == 1_500 && Math.Abs(codexUsage.WeekCostGbp - 0.002325 * 0.79) < 1e-12);

var stale = UsageHome();
Jsonl(Path.Combine(stale, "claude", "p", "old.jsonl"), Turn(usageNow.AddDays(-3), 1_000), usageNow.AddDays(-40));
Check("a transcript untouched for over 31 days is not scanned", !UsageLogAt(stale).Read(usageNow).Providers["claude"].HasHistory);

var growing = UsageHome();
var growingFile = Path.Combine(growing, "claude", "p", "live.jsonl");
var partial = Turn(usageMorning, 0, 7, "m2");
Jsonl(growingFile, Turn(usageMorning, 0, 10, "m1") + partial[..20]);
var growingLog = UsageLogAt(growing);
var beforeAppend = growingLog.Read(usageNow).Providers["claude"].Last7DaysTokens[6];
Jsonl(growingFile, partial[20..] + Turn(usageMorning, 0, 5), append: true);
var afterAppend = growingLog.Read(usageNow).Providers["claude"].Last7DaysTokens[6];
Check("a refresh picks up appended and completed lines without counting earlier ones twice",
    beforeAppend == 10 && afterAppend == 22 && growingLog.Read(usageNow).Providers["claude"].Last7DaysTokens[6] == 22);

var malformed = UsageHome();
Jsonl(Path.Combine(malformed, "claude", "p", "a.jsonl"), "not json\n{\"timestamp\":\"2026-12-03T10:00:00Z\",\"usage\":{\"input_tokens\":\n[\"usage\"]\n" + Turn(usageMorning, 42));
Check("malformed lines are skipped and the rest of the transcript still counts",
    UsageLogAt(malformed).Read(usageNow).Providers["claude"].Last7DaysTokens[6] == 42);

var sparse = UsageHome();
Jsonl(Path.Combine(sparse, "claude", "p", "a.jsonl"), Turn(usageNow.AddDays(-1), 100) + Turn(usageNow.AddDays(-3), 300) + Turn(usageNow.AddDays(-10), 1_000));
var sparseUsage = UsageLogAt(sparse).Read(usageNow).Providers["claude"];
Check("the daily average ignores days with no usage", sparseUsage.AverageDailyTokens == 200);
Check("rolling weeks put each day in its seven-day bucket, oldest first", sparseUsage.Weeks.SequenceEqual([0L, 0L, 1_000L, 400L]));

var late = UsageHome();
Jsonl(Path.Combine(late, "claude", "p", "a.jsonl"), Turn(new DateTimeOffset(2026, 12, 2, 23, 30, 0, TimeSpan.Zero), 500) + Turn(new DateTimeOffset(2026, 12, 2, 3, 0, 0, TimeSpan.Zero), 100));
Check("the busiest window stops at midnight as on the Mac", UsageLogAt(late).Read(usageNow).PeakWindow == "20:00–00:00");
Check("no usage has no busiest window", UsageLogAt(UsageHome()).Read(usageNow).PeakWindow is null);
// The parsed-turn cache, as the Mac's: a restart reads only what was appended since it last ran.
var cacheHome = UsageHome();
var cacheFile = Path.Combine(cacheHome, "usage-cache.bin");
var cachedClaude = Path.Combine(cacheHome, "claude", "p", "a.jsonl");
var cachedCodex = Path.Combine(cacheHome, "codex", "sessions", "rollout-a.jsonl");
UsageLog CachedLog() => new(Path.Combine(cacheHome, "claude"), Path.Combine(cacheHome, "codex"), TimeZoneInfo.Utc, cacheFile);
Jsonl(cachedClaude, Turn(usageMorning, 0, 10, "m1", "claude-opus-5-5"));
Jsonl(cachedCodex, CodexTurn(usageMorning, 1_000, 800, 600, 200));
var firstRun = CachedLog().Read(usageNow);
// Same length, same creation and modified times, different counts: only a reparse would see the change.
Jsonl(cachedClaude, Turn(usageMorning, 0, 20, "m1", "claude-opus-5-5"));
var restarted = CachedLog().Read(usageNow);
Check("a restart reuses saved turns, model pricing and Codex events instead of reparsing",
    File.Exists(cacheFile) && restarted.Providers["claude"].Last7DaysTokens[6] == 10 && restarted.Providers["codex"].Last7DaysTokens[6] == 1_000
    && Math.Abs(restarted.TodayCostGbp - firstRun.TodayCostGbp) < 1e-12 && UsageLogAt(cacheHome).Read(usageNow).Providers["claude"].Last7DaysTokens[6] == 20);
Jsonl(cachedClaude, Turn(usageMorning, 0, 5, "m2"), append: true);
Check("after a restart, lines appended since are added once", CachedLog().Read(usageNow).Providers["claude"].Last7DaysTokens[6] == 15);
File.Delete(cachedClaude);
// Longer than before, so only its new identity, not a shorter length, shows it was replaced.
Jsonl(cachedClaude, Turn(usageMorning, 0, 30, "m3") + Turn(usageMorning, 0, 1, "m4") + Turn(usageMorning, 0, 2, "m5"));
File.SetCreationTimeUtc(cachedClaude, usageNow.AddMinutes(-5).UtcDateTime);
Check("a log recreated at the same path is read from the start", CachedLog().Read(usageNow).Providers["claude"].Last7DaysTokens[6] == 33);
File.WriteAllText(cacheFile, "damaged");
Check("a damaged cache is ignored and the logs are read in full", CachedLog().Read(usageNow).Providers["claude"].Last7DaysTokens[6] == 33);
Directory.Delete(usageRoot, recursive: true);

Check("a prior week under 100K tokens shows as new, not a percentage",
    UsageLog.TrendPercent(200_000, 99_999) is null && UsageLog.TrendPercent(200_000, 100_000) == 100);
Check("a prior week under 5% of this week shows as new", UsageLog.TrendPercent(10_000_000, 400_000) is null && UsageLog.TrendPercent(90_000, 120_000) == -25);
Check("token counts are compact as on the Mac",
    UsageLog.Tokens(1_250_000_000) == "1.2B" && UsageLog.Tokens(63_400_000) == "63M" && UsageLog.Tokens(4_500) == "4K" && UsageLog.Tokens(999) == "999");
Check("spend shows pence under £100 and grouped pounds above", UsageLog.Money(4.5) == "£4.50" && UsageLog.Money(1_234.4) == "£1,234");

// Claude Code activity hooks: the installer must never damage a user's Claude Code settings.
var hookHome = Directory.CreateTempSubdirectory("reservegauge-hooks-").FullName;
try
{
    var claudeSettings = Path.Combine(hookHome, "settings.json");
    var hookScript = Path.Combine(hookHome, "ReserveGauge", "hooks", ClaudeHooks.ScriptName);
    const string userSettings = """
        {
          "statusLine": { "type": "command", "command": "powershell -File bridge.ps1" },
          "hooks": { "UserPromptSubmit": [ { "hooks": [ { "type": "command", "command": "python -S reminder.py", "timeout": 5 } ] } ] },
          "theme": "dark"
        }
        """;
    File.WriteAllText(claudeSettings, userSettings);
    var installed = ClaudeHooks.Install(claudeSettings, hookScript);
    var afterInstall = System.Text.Json.Nodes.JsonNode.Parse(File.ReadAllText(claudeSettings))!;
    Check("installing the hooks keeps the user's own hook, status line and other settings",
        installed is null && ClaudeHooks.IsInstalled(claudeSettings)
        && (string?)afterInstall["hooks"]!["UserPromptSubmit"]![0]!["hooks"]![0]!["command"] == "python -S reminder.py"
        && (string?)afterInstall["statusLine"]!["command"] == "powershell -File bridge.ps1" && (string?)afterInstall["theme"] == "dark");
    var once = File.ReadAllText(claudeSettings);
    _ = ClaudeHooks.Install(claudeSettings, hookScript);
    Check("installing twice adds nothing more", File.ReadAllText(claudeSettings) == once
        && afterInstall["hooks"]!["Stop"]!.AsArray().Count == 1 && afterInstall["hooks"]!["UserPromptSubmit"]!.AsArray().Count == 2);
    Check("the user's settings are backed up before the first change", File.ReadAllText(claudeSettings + ".reservegauge-activity-backup") == userSettings);
    var removed = ClaudeHooks.Uninstall(claudeSettings);
    Check("removing the hooks leaves the user's settings as they were",
        removed is null && !ClaudeHooks.IsInstalled(claudeSettings)
        && System.Text.Json.Nodes.JsonNode.DeepEquals(System.Text.Json.Nodes.JsonNode.Parse(File.ReadAllText(claudeSettings)), System.Text.Json.Nodes.JsonNode.Parse(userSettings)));
    File.WriteAllText(claudeSettings, "{ \"hooks\": [ ] }");
    Check("an unexpected hooks shape is refused and left alone", ClaudeHooks.Install(claudeSettings, hookScript) is not null && File.ReadAllText(claudeSettings) == "{ \"hooks\": [ ] }");
    File.WriteAllText(claudeSettings, "{ // a comment\n \"theme\": \"dark\" }");
    Check("a settings file that cannot be parsed is left alone", ClaudeHooks.Install(claudeSettings, hookScript) is not null && File.ReadAllText(claudeSettings).Contains("// a comment", StringComparison.Ordinal));

    // The shipped script, run as Claude Code runs it: it keeps the state and transcript, never the prompt.
    if (OperatingSystem.IsWindows())
    {
        var transcriptPath = Path.Combine(hookHome, "session.jsonl");
        int RunHook(string payload)
        {
            var start = new System.Diagnostics.ProcessStartInfo("powershell", $"-NoProfile -ExecutionPolicy Bypass -File \"{hookScript}\"") { RedirectStandardInput = true, UseShellExecute = false, CreateNoWindow = true };
            start.Environment["LOCALAPPDATA"] = hookHome;
            using var process = System.Diagnostics.Process.Start(start)!;
            process.StandardInput.Write(payload);
            process.StandardInput.Close();
            process.WaitForExit(30_000);
            return process.ExitCode;
        }
        string Payload(string hookEvent) => System.Text.Json.JsonSerializer.Serialize(new Dictionary<string, string>
        {
            ["session_id"] = "abc-123", ["transcript_path"] = transcriptPath, ["hook_event_name"] = hookEvent, ["prompt"] = "SECRET-PROMPT-TEXT",
        });
        var record = Path.Combine(hookHome, "ReserveGauge", "activity", "claude-sessions", "abc-123.json");
        var exit = RunHook(Payload("UserPromptSubmit"));
        var written = File.Exists(record) ? File.ReadAllText(record) : "";
        Check("the hook records a turn as working with its transcript, and never the prompt",
            exit == 0 && HookSessions.Parse(written) is { State: "working" } started && started.Transcript == transcriptPath && !written.Contains("SECRET", StringComparison.Ordinal));
        _ = RunHook(Payload("Stop"));
        Check("the hook records the end of a turn", HookSessions.Parse(File.ReadAllText(record)) is { State: "done" });
        Check("the hook never fails Claude Code, even on input it cannot read", RunHook("not json") == 0 && RunHook("{\"session_id\":\"../../x\",\"hook_event_name\":\"Stop\"}") == 0
            && !File.Exists(Path.Combine(hookHome, "x.json")));
    }
}
finally { Directory.Delete(hookHome, recursive: true); }

// Whether a hooked session is still working.
var hookNow = new DateTime(2026, 12, 4, 12, 0, 0, DateTimeKind.Utc);
DateTime? QuietFor(double minutes) => hookNow.AddMinutes(-minutes);
var turn = new HookRecord("working", hookNow.AddMinutes(-20), "t.jsonl");
Check("a turn stays working through eight quiet minutes of a long tool call",
    HookSessions.Working(turn, hookNow, _ => QuietFor(8), _ => false));
Check("a turn quiet for ten minutes is treated as over", !HookSessions.Working(turn, hookNow, _ => QuietFor(10), _ => false));
Check("an interrupted turn is not working", !HookSessions.Working(turn, hookNow, _ => QuietFor(2), _ => true));
Check("a finished turn is not working", !HookSessions.Working(turn with { State = "done" }, hookNow, _ => QuietFor(0), _ => false));
var waiting = new HookRecord("waiting", hookNow.AddMinutes(-3), "t.jsonl");
Check("waiting on a permission prompt is not work, until the transcript moves on",
    !HookSessions.Working(waiting, hookNow, _ => QuietFor(4), _ => false) && HookSessions.Working(waiting, hookNow, _ => QuietFor(1), _ => false));

var transcriptFolder = Directory.CreateTempSubdirectory("reservegauge-transcript-").FullName;
try
{
    var tail = Path.Combine(transcriptFolder, "t.jsonl");
    const string assistantLine = """{"type":"assistant","message":{"content":[{"type":"text","text":"Working on it"}]}}""";
    const string interruptLine = """{"type":"user","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}""";
    File.WriteAllLines(tail, [assistantLine, interruptLine, """{"type":"last-prompt","lastPrompt":"x"}""", """{"type":"cost-state"}"""]);
    Check("an interruption is found behind the bookkeeping lines written after it", HookSessions.Interrupted(tail));
    File.WriteAllLines(tail, [interruptLine, assistantLine]);
    Check("a turn that carried on after an interruption is not interrupted", !HookSessions.Interrupted(tail));
    File.WriteAllLines(tail, [assistantLine, interruptLine.Replace("{\"type\":\"user\"", "{\"type\":\"user\",\"isSidechain\":true", StringComparison.Ordinal)]);
    Check("a subagent's interruption does not end the main turn", !HookSessions.Interrupted(tail));
}
finally { Directory.Delete(transcriptFolder, recursive: true); }

// Settings written by an older version, and by a newer one with keys this version does not know.
var oldSettings = Path.Combine(appData, "old-settings.json");
File.WriteAllText(oldSettings, """{"ShowRemaining":false,"Providers":{"grok":{"Enabled":false,"OnDashboard":true,"OnStrip":true}},"FutureChoice":{"kept":1}}""");
var upgraded = AppSettings.Load(oldSettings);
Check("an older settings file loads with the Mac's defaults for the new choices and keeps its own",
    upgraded is { ShowRemaining: false, DemoMode: false, AlertsEnabled: false, AlertUsageWarnings: true, AlertOnReset: true, AlertsSnoozedUntil: null, TaskbarActivity: true, ShowSpendTracking: true, SpendInGbp: true }
    && !upgraded.For("grok").Enabled);
Check("a save keeps settings keys this version does not know", upgraded.Save(oldSettings) && File.ReadAllText(oldSettings).Contains("\"FutureChoice\"", StringComparison.Ordinal));

// Alerts: the Mac's thresholds, sent once per window and reset, with what was sent kept across a restart.
var alerting = new AppSettings { AlertsEnabled = true };
Snapshot Session(DateTimeOffset at, double used, DateTimeOffset resets) => new("codex", at, resets, used, 100 - used, 300);
string AlertsFile() => Path.Combine(appData, $"alerts-{Guid.NewGuid():N}.json");
var busyPath = AlertsFile();
var highUse = Session(now, 75, now.AddHours(2));
var first = new Alerts(busyPath).Evaluate(alerting, [highUse], now);
Check("5h usage above 70% warns, worded as the Mac", first.Count == 1 && first[0].Title == "Codex 5h usage high" && first[0].Body == "5h usage is above 70% (now 75%).");
Check("the same warning is not sent again after a restart",
    new Alerts(busyPath).Evaluate(alerting, [highUse with { Timestamp = now.AddMinutes(1), UsedPercent = 76 }], now.AddMinutes(1)).Count == 0);
Check("the same warning comes again for the next window",
    new Alerts(busyPath).Evaluate(alerting, [Session(now.AddHours(3), 75, now.AddHours(7))], now.AddHours(3)).Count == 1);
Check("alerts switched off send nothing", new Alerts(AlertsFile()).Evaluate(new AppSettings(), [highUse], now).Count == 0);
Check("demo mode sends no alerts", new Alerts(AlertsFile()).Evaluate(new AppSettings { AlertsEnabled = true, DemoMode = true }, [highUse], now).Count == 0);
var snoozePath = AlertsFile();
var snoozed = new AppSettings { AlertsEnabled = true, AlertsSnoozedUntil = now.AddHours(1) };
Check("a snoozed alert waits", new Alerts(snoozePath).Evaluate(snoozed, [highUse], now).Count == 0);
Check("the snooze ends at its time, and survives a settings reload",
    snoozed.Save(Path.Combine(appData, "snoozed.json")) && AppSettings.Load(Path.Combine(appData, "snoozed.json")) is var reloaded
    && new Alerts(snoozePath).Evaluate(reloaded, [highUse with { Timestamp = now.AddMinutes(61) }], now.AddMinutes(61)).Count == 1);
var resetsOnly = new AppSettings { AlertsEnabled = true, AlertUsageWarnings = false };
var quiet = Session(now, 10, now.AddMinutes(30));
var duePath = AlertsFile();
Check("a reset reminder waits for the reset", new Alerts(duePath).Evaluate(resetsOnly, [quiet], now).Count == 0);
var due = new Alerts(duePath).Evaluate(resetsOnly, [quiet], now.AddMinutes(31));
Check("a reset reminder goes when the reset is due, worded as the Mac",
    due.Count == 1 && due[0].Title == "Codex expected reset is due" && due[0].Body == "Open ReserveGauge to refresh your 5-hour usage.");
Check("a reset reminder goes once, even after a restart", new Alerts(duePath).Evaluate(resetsOnly, [quiet], now.AddMinutes(32)).Count == 0);
var nextPath = AlertsFile();
new Alerts(nextPath).Evaluate(resetsOnly, [quiet], now);
Check("a reading of the next window, taken after the reset, does not cancel the reminder",
    new Alerts(nextPath).Evaluate(resetsOnly, [quiet, Session(now.AddMinutes(31), 0, now.AddMinutes(331))], now.AddMinutes(31)).Count == 1);
var movedPath = AlertsFile();
new Alerts(movedPath).Evaluate(resetsOnly, [quiet], now);
var resetEarly = Session(now.AddMinutes(20), 1, now.AddHours(5));
Check("a window that reset before its reminder was due withdraws the stale reminder", new Alerts(movedPath).Evaluate(resetsOnly, [quiet, resetEarly], now.AddMinutes(31)).Count == 0);
var missedPath = AlertsFile();
new Alerts(missedPath).Evaluate(resetsOnly, [quiet], now);
Check("a reminder missed while the app was closed is not sent late", new Alerts(missedPath).Evaluate(resetsOnly, [quiet], now.AddHours(2)).Count == 0);

// CSV export, in the shape the Mac's export uses, whatever the PC's number format.
var exportPath = Path.Combine(appData, "export.csv");
var culture = System.Globalization.CultureInfo.CurrentCulture;
System.Globalization.CultureInfo.CurrentCulture = new System.Globalization.CultureInfo("de-DE");
var exported = HistoryTools.ExportCsv([Session(now, 40.5, now.AddHours(2)), Session(now.AddHours(-1), 30, now.AddHours(2)) with { LowConfidence = true }], exportPath);
System.Globalization.CultureInfo.CurrentCulture = culture;
var csv = File.ReadAllLines(exportPath);
Check("the CSV export has the header and one row per reading, oldest first, with dots for decimals",
    exported && csv.Length == 3
    && csv[0] == "timestamp,provider,window,usedPercent,remainingPercent,resetAt,windowStart,confidence"
    && csv[1] == "2026-12-02T11:00:00Z,codex,5h,30,70,2026-12-02T14:00:00Z,2026-12-02T09:00:00Z,low"
    && csv[2] == "2026-12-02T12:00:00Z,codex,5h,40.5,59.5,2026-12-02T14:00:00Z,2026-12-02T09:00:00Z,high");
Check("an export to a folder that cannot be written reports failure", !HistoryTools.ExportCsv([], Path.Combine(appData, "missing", "export.csv")));

// Diagnostics leave out secrets and anything naming the person.
var redacted = HistoryTools.Redact("""
    note: token sk-ant-api03-abcdefghijk and Bearer eyJhbGciOi.eyJzdWIiOi.c2lnbmF0dXJl failed for sam@example.com
    account 123e4567-e89b-12d3-a456-426614174000 at C:\Users\Sam.Smith\.claude\projects and D:\Work\Sam.Smith\logs
    """, @"C:\Users\Sam.Smith", "Sam.Smith");
Check("diagnostics remove tokens, emails, account ids and the user's name",
    !redacted.Contains("sk-ant", StringComparison.Ordinal) && !redacted.Contains("eyJ", StringComparison.Ordinal) && !redacted.Contains("example.com", StringComparison.Ordinal)
    && !redacted.Contains("123e4567", StringComparison.Ordinal) && !redacted.Contains("Sam.Smith", StringComparison.OrdinalIgnoreCase)
    && redacted.Contains(@"%USERPROFILE%\.claude\projects", StringComparison.Ordinal));

// Demo mode shows example data and never writes to, or replaces, the saved history.
var realLine = $$$"""{"provider":"codex","timestamp":"{{{DateTimeOffset.UtcNow.AddMinutes(-5):o}}}","resetAt":"{{{DateTimeOffset.UtcNow.AddHours(3):o}}}","usedPercent":12,"remainingPercent":88,"windowDurationMins":300}""";
var storedHistory = Path.Combine(appData, "snapshots.ndjson");
File.WriteAllText(storedHistory, realLine + "\n");
var before = File.ReadAllBytes(storedHistory);
var filesBefore = Directory.GetFiles(appData).Length;
var demoChecks = new List<(string, bool)>();
var sta = new Thread(() =>
{
    AppSettings.Current.DemoMode = true;
    try
    {
        var dashboard = new DashboardWindow();
        dashboard.RefreshAsync(force: true).GetAwaiter().GetResult();
        var shown = dashboard.ReadSnapshots();
        demoChecks.Add(("demo mode shows example readings for every provider", ProviderInfo.All.All(p => QuotaWindow.For(p.Key, shown).Count > 0)));
        var weekly = QuotaWindow.For("claude", shown).Last();
        demoChecks.Add(("the demo's weekly window has enough history for a usual-pattern forecast and what-ifs",
            weekly.Forecast.Basis == ForecastBasis.UsualPattern && Scenarios.For("claude", weekly, "medium", false, DateTimeOffset.UtcNow).Count > 0));
        demoChecks.Add(("demo agents: Codex running two, Claude Code one, Gemini finished",
            AgentActivity.For("codex") == new AgentActivity.Reading(AgentState.Working, 2) && AgentActivity.For("claude").Count == 1 && AgentActivity.For("gemini").State == AgentState.Finished));
        demoChecks.Add(("demo mode cannot export history", !dashboard.ExportHistory(Path.Combine(appData, "demo-export.csv"))));
        demoChecks.Add(("demo mode cannot reset history", !dashboard.ResetHistory()));
        demoChecks.Add(("demo mode leaves the saved history, usage cache and alert record untouched",
            File.ReadAllBytes(storedHistory).AsSpan().SequenceEqual(before) && Directory.GetFiles(appData).Length == filesBefore));
        AppSettings.Current.DemoMode = false;
        demoChecks.Add(("turning demo mode off shows the saved readings again", dashboard.ReadSnapshots() is [{ Provider: "codex", UsedPercent: 12 }]));
    }
    catch (Exception exception) { demoChecks.Add(($"demo dashboard ran ({exception.GetType().Name}: {exception.Message})", false)); }
    finally { AppSettings.Current.DemoMode = false; }
});
sta.SetApartmentState(ApartmentState.STA);
sta.Start();
sta.Join();
foreach (var (name, passed) in demoChecks) { Check(name, passed); }
Check("the demo dashboard checks ran", demoChecks.Count == 7);

// The Start menu entry, in a scratch folder: written once, left alone when right, and moved when the app moves.
StartMenu.Folder = Path.Combine(appData, "Programs");
var oldCopy = Path.Combine(appData, "old", "ReserveGauge.exe");
var newCopy = Path.Combine(appData, "new", "ReserveGauge.exe");
var made = StartMenu.Ensure(oldCopy);
Check("a missing Start menu entry is created for the app", made && string.Equals(StartMenu.Target(StartMenu.ShortcutPath), oldCopy, StringComparison.OrdinalIgnoreCase));
Check("a correct Start menu entry is left alone", !StartMenu.Ensure(oldCopy));
Check("the Start menu entry follows the app to a new folder", StartMenu.Ensure(newCopy) && string.Equals(StartMenu.Target(StartMenu.ShortcutPath), newCopy, StringComparison.OrdinalIgnoreCase));

Directory.Delete(appData, recursive: true);
Console.WriteLine(failures == 0 ? "All checks passed." : $"{failures} check(s) failed.");
return failures == 0 ? 0 : 1;
