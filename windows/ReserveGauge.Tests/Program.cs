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
Check("a release without a published checksum is offered as a download page only", Updates.Compare(releaseList.RootElement, new Version(0, 1, 7)).Package is null);

// In-place updates: a scratch install folder, a ZIP built here, and a stand-in for starting the new copy.
var goodDigest = new string('a', 64);
using var assetList = JsonDocument.Parse($$"""
    [{"tag_name":"windows-v0.1.16-preview.1","draft":false,"assets":[{"name":"other.zip","digest":"sha256:{{new string('b', 64)}}","size":5,"browser_download_url":"https://evil.example/x.zip"},
    {"name":"ReserveGauge-Windows-preview.zip","digest":"sha256:{{goodDigest.ToUpperInvariant()}}","size":1234,"browser_download_url":"https://evil.example/app.zip"}]},
    {"tag_name":"windows-v0.1.15-preview.1","draft":false,"assets":[]}]
    """);
Check("the update installs the named ZIP from an address built from the tag, never one taken from the reply",
    Updates.Compare(assetList.RootElement, new Version(0, 1, 15)).Package is { } offered
    && offered.Url == "https://github.com/Reservegauge/ReserveGauge/releases/download/windows-v0.1.16-preview.1/ReserveGauge-Windows-preview.zip"
    && offered.Sha256 == goodDigest && offered.Size == 1234);
using var badDigest = JsonDocument.Parse("""[{"tag_name":"windows-v0.1.16-preview.1","draft":false,"assets":[{"name":"ReserveGauge-Windows-preview.zip","digest":"md5:abc","size":10}]}]""");
Check("a checksum that is not SHA-256 is not trusted", Updates.Compare(badDigest.RootElement, new Version(0, 1, 15)).Package is null);
Check("only the published ReserveGauge.exe replaces itself, never a development build",
    Updates.IsPublishedApp(@"C:\Users\me\AppData\Local\Programs\ReserveGauge\ReserveGauge.exe") && !Updates.IsPublishedApp(@"C:\src\bin\Release\ReserveGauge.Windows.exe"));

byte[] ZipOf(params (string Name, string Text)[] files)
{
    using var memory = new MemoryStream();
    using (var archive = new System.IO.Compression.ZipArchive(memory, System.IO.Compression.ZipArchiveMode.Create, leaveOpen: true))
    {
        foreach (var (name, text) in files)
        {
            using var writer = new StreamWriter(archive.CreateEntry(name).Open());
            writer.Write(text);
        }
    }
    return memory.ToArray();
}
(string Folder, string Staging) FreshInstall(string name)
{
    var folder = Path.Combine(appData, name, "app");
    Directory.CreateDirectory(folder);
    File.WriteAllText(Path.Combine(folder, "ReserveGauge.exe"), "old app");
    File.WriteAllText(Path.Combine(folder, "LICENSE.txt"), "old licence");
    return (folder, Path.Combine(appData, name, "update"));
}
Updates.Package PackageFor(byte[] zip) => new("https://example.invalid/app.zip", Convert.ToHexStringLower(System.Security.Cryptography.SHA256.HashData(zip)), zip.Length);
Func<Stream, Task> Serve(byte[] bytes) => stream => stream.WriteAsync(bytes).AsTask();
var release = ZipOf(("ReserveGauge.exe", "new app"), ("LICENSE.txt", "new licence"), ("NOTICE.txt", "new notice"));

var (okFolder, okStaging) = FreshInstall("update-ok");
string? launched = null;
var okProblem = await Updates.Install(PackageFor(release), okFolder, okStaging, Serve(release), exe => { launched = exe; return true; });
Check("a checked update replaces the app and its licences, keeps the old files until it starts, and starts the new copy",
    okProblem is null && File.ReadAllText(Path.Combine(okFolder, "ReserveGauge.exe")) == "new app" && File.ReadAllText(Path.Combine(okFolder, "NOTICE.txt")) == "new notice"
    && File.ReadAllText(Path.Combine(okFolder, "ReserveGauge.exe.old")) == "old app" && launched == Path.Combine(okFolder, "ReserveGauge.exe") && !Directory.Exists(okStaging));
Updates.CleanUp(okFolder);
Check("the new copy removes the files it replaced", Directory.GetFiles(okFolder, "*.old").Length == 0 && File.Exists(Path.Combine(okFolder, "ReserveGauge.exe")));

bool Untouched(string folder) => File.ReadAllText(Path.Combine(folder, "ReserveGauge.exe")) == "old app" && File.ReadAllText(Path.Combine(folder, "LICENSE.txt")) == "old licence"
    && Directory.GetFiles(folder).Length == 2;
var (tamperedFolder, tamperedStaging) = FreshInstall("update-tampered");
var tampered = ZipOf(("ReserveGauge.exe", "other app"));
var tamperedLaunched = false;
var tamperedProblem = await Updates.Install(PackageFor(release) with { Size = tampered.Length }, tamperedFolder, tamperedStaging, Serve(tampered), _ => tamperedLaunched = true);
Check("a download that does not match the published checksum installs nothing", tamperedProblem is not null && tamperedProblem.Contains("checksum") && Untouched(tamperedFolder) && !tamperedLaunched && !Directory.Exists(tamperedStaging));
var (shortFolder, shortStaging) = FreshInstall("update-short");
Check("an incomplete download installs nothing",
    await Updates.Install(PackageFor(release), shortFolder, shortStaging, Serve(release[..^10]), _ => true) is { } shortProblem && shortProblem.Contains("incomplete") && Untouched(shortFolder));
var (strangeFolder, strangeStaging) = FreshInstall("update-strange");
var nested = ZipOf(("ReserveGauge.exe", "new app"), (@"..\escape.txt", "x"));
var noApp = ZipOf(("LICENSE.txt", "new licence"));
Check("a ZIP with folders or without ReserveGauge.exe installs nothing",
    await Updates.Install(PackageFor(nested), strangeFolder, strangeStaging, Serve(nested), _ => true) is not null
    && await Updates.Install(PackageFor(noApp), strangeFolder, strangeStaging, Serve(noApp), _ => true) is not null
    && Untouched(strangeFolder) && !File.Exists(Path.Combine(appData, "update-strange", "escape.txt")));
var (failFolder, failStaging) = FreshInstall("update-no-start");
Check("if the new copy cannot start, the old files are put back and the current copy keeps running",
    await Updates.Install(PackageFor(release), failFolder, failStaging, Serve(release), _ => false) is { } startProblem && startProblem.Contains("kept") && Untouched(failFolder));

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

// T3 Code: an agent running a long command is silent in its transcript but still listed as running.
var t3Database = Path.Combine(Path.GetTempPath(), "rg-t3-" + Guid.NewGuid().ToString("N") + ".sqlite");
[System.Runtime.InteropServices.DllImport("winsqlite3.dll")] static extern int sqlite3_open([System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.LPUTF8Str)] string file, out nint db);
[System.Runtime.InteropServices.DllImport("winsqlite3.dll")] static extern int sqlite3_exec(nint db, [System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.LPUTF8Str)] string sql, nint callback, nint argument, nint error);
[System.Runtime.InteropServices.DllImport("winsqlite3.dll")] static extern int sqlite3_close(nint db);
_ = sqlite3_open(t3Database, out var t3Handle);
_ = sqlite3_exec(t3Handle, """
    create table orchestration_v2_projection_runs(run_id text, thread_id text, provider text, status text, payload_json text, completed_at text);
    create table orchestration_v2_projection_threads(thread_id text, payload_json text);
    create table orchestration_v2_projection_subagents(run_id text, child_thread_id text, driver text, status text, payload_json text, completed_at text);
    insert into orchestration_v2_projection_runs (run_id, thread_id, provider, status, payload_json) values
        ('r1','main','antigravity','running','{"modelSelection":{"model":"big"}}'),
        ('r2','child','codex','running','{"modelSelection":{"model":"delegated"}}'),
        ('r3','later','antigravity','queued','{}'),
        ('r4','old','claudeAgent','completed','{}'),
        ('r5','fresh','claudeAgent','starting','{"modelSelection":{"model":"warming"}}');
    insert into orchestration_v2_projection_runs values ('r6','stale','codex','running','{}','2026-01-01');
    insert into orchestration_v2_projection_threads values ('main','{}'), ('child','{"lineage":{"relationshipToParent":"subagent"}}');
    insert into orchestration_v2_projection_subagents (run_id, child_thread_id, driver, status, payload_json) values
        ('r1','child','codex','running','{"model":"delegated"}'),
        ('r1',null,'claudeAgent','running','{"model":"native"}'),
        ('r1',null,'antigravity','idle','{"model":"stale"}'),
        ('r4',null,'claudeAgent','running','{"model":"orphan"}');
    """, 0, 0, 0);
_ = sqlite3_close(t3Handle);
var t3Agents = T3Runs.Read(t3Database);
Check("T3 agents and subagents, starting ones included, are listed once each with their model, leaving out queued, finished, idle and orphaned ones",
    t3Agents.SequenceEqual([new T3Agent("gemini", "big", false), new T3Agent("claude", "warming", false), new T3Agent("codex", "delegated", true), new T3Agent("claude", "native", true)]));
Check("a missing T3 database counts no agents", T3Runs.Read(t3Database + ".missing").Count == 0);
File.Delete(t3Database);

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

    // Codex shares the script; a user's own Codex hook must survive both directions.
    var codexHooks = Path.Combine(hookHome, "codex", "hooks.json");
    Check("without Codex on the PC no Codex file is made", ClaudeHooks.InstallCodex(codexHooks, hookScript) is null && !File.Exists(codexHooks));
    Directory.CreateDirectory(Path.GetDirectoryName(codexHooks)!);
    const string userCodex = """{ "hooks": { "PreToolUse": [ { "hooks": [ { "type": "command", "command": "guard.cmd" } ] } ] } }""";
    File.WriteAllText(codexHooks, userCodex);
    Check("removing hooks from a Codex file without ours leaves it byte for byte", ClaudeHooks.UninstallCodex(codexHooks) is null && File.ReadAllText(codexHooks) == userCodex);
    File.WriteAllText(claudeSettings, "{}");
    _ = ClaudeHooks.Install(claudeSettings, hookScript);
    Check("hooks on without Codex's entries are offered an update", ClaudeHooks.NeedsUpdate(claudeSettings, codexHooks));
    var codexInstalled = ClaudeHooks.InstallCodex(codexHooks, hookScript);
    var codexAfter = System.Text.Json.Nodes.JsonNode.Parse(File.ReadAllText(codexHooks))!["hooks"]!;
    Check("Codex gets subagent hooks beside the user's own",
        codexInstalled is null && !ClaudeHooks.NeedsUpdate(claudeSettings, codexHooks)
        && (string?)codexAfter["PreToolUse"]![0]!["hooks"]![0]!["command"] == "guard.cmd"
        && ((string?)codexAfter["SubagentStart"]![0]!["hooks"]![0]!["command"])!.EndsWith(" codex", StringComparison.Ordinal)
        && codexAfter["SubagentStop"] is not null && codexAfter["SessionEnd"] is not null && codexAfter["Stop"] is null);
    Check("removing the Codex hooks leaves the user's own", ClaudeHooks.UninstallCodex(codexHooks) is null
        && System.Text.Json.Nodes.JsonNode.DeepEquals(System.Text.Json.Nodes.JsonNode.Parse(File.ReadAllText(codexHooks)), System.Text.Json.Nodes.JsonNode.Parse(userCodex)));

    // The shipped script, run as Claude Code runs it: it keeps the state and transcript, never the prompt.
    if (OperatingSystem.IsWindows())
    {
        var transcriptPath = Path.Combine(hookHome, "session.jsonl");
        int RunHook(string payload, string argument = "")
        {
            var start = new System.Diagnostics.ProcessStartInfo("powershell", $"-NoProfile -ExecutionPolicy Bypass -File \"{hookScript}\" {argument}") { RedirectStandardInput = true, UseShellExecute = false, CreateNoWindow = true };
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

        string Child(string hookEvent, string agent) => System.Text.Json.JsonSerializer.Serialize(new Dictionary<string, string>
        {
            ["session_id"] = "abc-123", ["agent_id"] = agent, ["hook_event_name"] = hookEvent,
        });
        var subagents = Path.Combine(hookHome, "ReserveGauge", "activity", "subagents");
        int Running(string tool) => AgentScan.Subagents(Path.Combine(subagents, tool), DateTime.UtcNow);
        _ = RunHook(Child("SubagentStart", "a1"));
        _ = RunHook(Child("SubagentStart", "a2"));
        _ = RunHook(Child("SubagentStart", "c1"), "codex");
        Check("each running subagent is counted for its own provider", Running("claude") == 2 && Running("codex") == 1);
        _ = RunHook(Child("SubagentStop", "a1"));
        Check("a stopped subagent is no longer counted", Running("claude") == 1);
        _ = RunHook(Payload("SessionEnd"), "codex");
        Check("a session's end clears its subagents, and Codex writes no Claude turn record",
            Running("codex") == 0 && Running("claude") == 1 && HookSessions.Parse(File.ReadAllText(record)) is { State: "done" });
        Check("a marker left for an hour is dropped", AgentScan.Subagents(Path.Combine(subagents, "claude"), DateTime.UtcNow + AgentScan.MarkerLife) == 0 && Running("claude") == 0);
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
    upgraded is { ShowRemaining: false, DemoMode: false, AlertsEnabled: false, AlertUsageWarnings: true, AlertOnReset: true, AlertsSnoozedUntil: null, TaskbarActivity: true, ShowSpendTracking: true, SpendInGbp: true, ShowAntigravityPartnerModels: false }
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
    && csv[0] == "timestamp,provider,window,usedPercent,remainingPercent,resetAt,windowStart,confidence,limitId,limitName"
    && csv[1] == "2026-12-02T11:00:00Z,codex,5h,30,70,2026-12-02T14:00:00Z,2026-12-02T09:00:00Z,low,,"
    && csv[2] == "2026-12-02T12:00:00Z,codex,5h,40.5,59.5,2026-12-02T14:00:00Z,2026-12-02T09:00:00Z,high,,");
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

// Antigravity model groups: each group is its own quota, as the Mac's AntigravityUsage reports them.
const string GeminiGroup = "antigravity:gemini-models";
const string PartnerGroup = "antigravity:claude-and-gpt-models";
string Iso(DateTimeOffset at) => at.ToString("O", System.Globalization.CultureInfo.InvariantCulture);
string AgyBucket(string window, string remaining, DateTimeOffset resets) => $$"""{"window":"{{window}}","remaining_fraction":{{remaining}},"reset_time":"{{Iso(resets)}}"}""";
string AgyGroup(string name, params string[] buckets) => $$"""{"name":"{{name}}","buckets":[{{string.Join(",", buckets)}}]}""";
string AgyReply(params string[] groups) => """{"status":"SUCCESS","num_turns":0,"command":{"data":{"groups":[""" + string.Join(",", groups) + "]}}}";
(List<Snapshot> Snapshots, string Status) ParseAgy(string json) { using var d = JsonDocument.Parse(json); return ProviderFetcher.ParseGeminiUsage(d.RootElement, now); }
bool Close(double actual, double expected) => Math.Abs(actual - expected) < 1e-9;
var agySoon = now.AddHours(3);
var agyWeek = now.AddDays(4);

var parsedAgy = ParseAgy(AgyReply(
    AgyGroup("Gemini Models", AgyBucket("5h", "0.85", agySoon), AgyBucket("weekly", "0.74", agyWeek)),
    AgyGroup("Claude and GPT models", AgyBucket("5h", "0.4", agySoon.AddMinutes(-45)), AgyBucket("weekly", "0.6", agyWeek)),
    AgyGroup(" gemini   models ", AgyBucket("5h", "0.01", agySoon)),
    AgyGroup("   ", AgyBucket("5h", "0.5", agySoon)),
    AgyGroup("Doubled", AgyBucket("5h", "0.5", agySoon), AgyBucket("5h", "0.6", agySoon), AgyBucket("weekly", "0.5", agyWeek)),
    AgyGroup("Bad Values", AgyBucket("5h", "1.5", agySoon), AgyBucket("weekly", "\"NaN\"", agyWeek)),
    AgyGroup("Negative", AgyBucket("5h", "-0.1", agySoon))));
Check("each Antigravity model group and window is its own reading, in payload order",
    parsedAgy.Status == "ok" && parsedAgy.Snapshots.Select(s => s.SeriesKey).SequenceEqual([$"{GeminiGroup}@300", $"{GeminiGroup}@10080", $"{PartnerGroup}@300", $"{PartnerGroup}@10080", "antigravity:doubled@10080"])
    && parsedAgy.Snapshots[0] is { Provider: "gemini", LimitName: "Gemini Models" } gem && Close(gem.UsedPercent, 15) && Close(gem.RemainingPercent, 85) && gem.ResetAt == agySoon
    && parsedAgy.Snapshots[2] is { LimitName: "Claude and GPT in Antigravity", IsPartnerGroup: true } partnerReading && Close(partnerReading.UsedPercent, 60));
Check("a repeated group name keeps the first, and a window reported twice in a group is left out",
    parsedAgy.Snapshots.Count(s => s.LimitId == GeminiGroup) == 2 && parsedAgy.Snapshots.Single(s => s.LimitId == "antigravity:doubled").WindowDurationMins == 10_080);
var emptyFirstCopy = ParseAgy(AgyReply(
    AgyGroup("Gemini Models"), AgyGroup("Gemini Models", AgyBucket("5h", "2", agySoon)),
    AgyGroup("Gemini Models", AgyBucket("5h", "0.7", agySoon)), AgyGroup("Gemini Models", AgyBucket("5h", "0.1", agySoon))));
Check("a repeated group name with no usable window does not block a later valid copy",
    emptyFirstCopy is { Status: "ok", Snapshots: [{ LimitId: GeminiGroup, WindowDurationMins: 300 } secondCopy] } && Close(secondCopy.UsedPercent, 30));
Check("out-of-range and non-numeric remaining fractions are rejected",
    !parsedAgy.Snapshots.Any(s => s.LimitId is "antigravity:bad-values" or "antigravity:negative"));
Check("Antigravity group ids and names follow the Mac, with separator-safe fallback ids",
    AntigravityGroup.LimitId("Gemini Models") == GeminiGroup && AntigravityGroup.LimitId("Claude and GPT models") == PartnerGroup
    && AntigravityGroup.LimitId("  ***  ") == "antigravity:group-2a2a2a" && AntigravityGroup.DisplayName(" Claude and GPT models ") == "Claude and GPT in Antigravity"
    && AntigravityGroup.ShortName("Claude and GPT in Antigravity", PartnerGroup) == "Claude & GPT" && AntigravityGroup.ShortName("Gemini Models", GeminiGroup) == "Gemini"
    && AntigravityGroup.ShortName("Experimental Models", "antigravity:experimental-models") == "Experimental Models");
var mixedExpiry = ParseAgy(AgyReply(AgyGroup("Gemini Models", AgyBucket("5h", "0", now.AddMinutes(-1)), AgyBucket("weekly", "0.5", agyWeek))));
Check("an expired bucket is never kept beside a current one", mixedExpiry is { Status: "ok", Snapshots: [{ WindowDurationMins: 10_080 }] });
Check("a reply with only expired buckets waits for the quota to refresh",
    ParseAgy(AgyReply(AgyGroup("Gemini Models", AgyBucket("5h", "0", now), AgyBucket("weekly", "0.2", now.AddDays(-1))))) is { Snapshots: [], Status: "Awaiting quota refresh." });
Check("a reply that is not a quota report is refused",
    ParseAgy("""{"status":"SUCCESS","num_turns":1,"command":{"data":{"groups":[]}}}""").Status == "Gemini quota reply was not a quota report."
    && ParseAgy("""{"status":"ERROR","num_turns":0}""").Status == "Gemini quota reply was not a quota report."
    && ParseAgy("""{"status":"SUCCESS","num_turns":"0"}""").Status == "Gemini quota reply was not a quota report."
    && ParseAgy("[]").Status == "Gemini quota reply was not a quota report.");
Check("an empty or malformed Antigravity report reads as no quota, without throwing",
    ParseAgy(AgyReply()).Status == "Antigravity reported no quota for this account."
    && ParseAgy("""{"status":"SUCCESS","num_turns":0,"command":{"data":{"groups":{}}}}""").Status == "Antigravity reported no quota for this account."
    && ParseAgy("""{"status":"SUCCESS","num_turns":0,"command":"none"}""").Status == "Antigravity reported no quota for this account."
    && ParseAgy("""{"status":"SUCCESS","num_turns":0,"command":{"data":{"groups":[1,{"name":5},{"name":"G","buckets":{}},{"name":"H","buckets":[1,{"window":5}]}]}}}""").Status == "Antigravity reported no quota for this account.");

var agyFolder = Directory.CreateTempSubdirectory("reservegauge-agy-").FullName;
try
{
    var agyHistory = Path.Combine(agyFolder, "snapshots.ndjson");
    ProviderFetcher.AppendReport(agyHistory, parsedAgy.Snapshots);
    ProviderFetcher.AppendReport(agyHistory, [At(0, 20)]);
    var written = File.ReadAllLines(agyHistory);
    var reread = SnapshotReader.Read(agyHistory);
    Check("a grouped report names its groups and windows in payload order and survives the history format",
        reread.Where(s => s.Provider == "gemini").All(s => s.ReportedSeries!.SequenceEqual(parsedAgy.Snapshots.Select(p => p.SeriesKey)))
        && reread.Where(s => s.Provider == "gemini").Select(s => (s.LimitId, s.LimitName)).SequenceEqual(parsedAgy.Snapshots.Select(s => (s.LimitId, s.LimitName))));
    Check("one-quota reports stay compact: no group fields and no nulls on disk",
        written[^1].Contains("\"reportedWindows\"", StringComparison.Ordinal) && !written[^1].Contains("limitId", StringComparison.Ordinal)
        && !written[^1].Contains("reportedSeries", StringComparison.Ordinal) && !written.Any(line => line.Contains("null", StringComparison.Ordinal))
        && reread[^1] is { Provider: "codex", LimitId: null, ReportedSeries: null });

    // Claude's status-line bridge writes a limit id; its readings must stay one series with the account's.
    var bridged = Path.Combine(agyFolder, "claude.ndjson");
    var oldHour = now.AddDays(-3).AddMinutes(-now.AddDays(-3).Minute);
    string ClaudeBridge(DateTimeOffset at, double used, DateTimeOffset resets) =>
        $$"""{"provider":"claude","timestamp":"{{Iso(at)}}","resetAt":"{{Iso(resets)}}","usedPercent":{{used}},"remainingPercent":{{100 - used}},"windowDurationMins":300,"limitId":"claude-fiveHour","limitName":"fiveHour","source":"claude.statusline","historyLock":1}""";
    File.WriteAllLines(bridged, [ClaudeBridge(now.AddMinutes(-30), 30, now.AddHours(2))]);
    ProviderFetcher.AppendReport(bridged, [new Snapshot("claude", now, now.AddHours(2), 34, 66, 300)]);
    var claudeReadings = SnapshotReader.Read(bridged);
    Check("a Claude status-line reading and an account reading are one five-hour window",
        claudeReadings.All(s => s.LimitId is null && s.LimitName is null && s.ReportedSeries is null)
        && QuotaWindow.For("claude", claudeReadings, now) is [{ Latest.UsedPercent: 34 }]);
    File.WriteAllLines(bridged, [ClaudeBridge(oldHour.AddMinutes(10), 10, oldHour.AddHours(4)), ClaudeBridge(oldHour.AddMinutes(1), 9, oldHour.AddHours(4))]);
    ProviderFetcher.AppendReport(bridged, [new Snapshot("claude", oldHour.AddMinutes(20), oldHour.AddHours(4), 12, 88, 300)]);
    History.Compact(bridged, now, whenLargerThan: 0);
    Check("Claude's bridge and account readings share one hourly slot in compaction", SnapshotReader.Read(bridged) is [{ UsedPercent: 12 }]);

    // Compaction keeps one reading an hour for each model group, and leaves the other providers as they were.
    var compacting = Path.Combine(agyFolder, "compact.ndjson");
    Snapshot Old(string provider, string? limitId, double minute, double used) =>
        new(provider, oldHour.AddMinutes(minute), oldHour.AddHours(4), used, 100 - used, 300, LimitId: limitId, LimitName: limitId is null ? null : limitId == PartnerGroup ? "Claude and GPT in Antigravity" : "Gemini Models");
    foreach (var reading in new[] { Old("gemini", GeminiGroup, 10, 11), Old("gemini", PartnerGroup, 12, 50), Old("codex", null, 13, 5), Old("gemini", GeminiGroup, 20, 12), Old("gemini", PartnerGroup, 22, 55), Old("codex", null, 23, 6) })
    {
        ProviderFetcher.AppendReport(compacting, [reading]);
    }
    History.Compact(compacting, now, whenLargerThan: 0);
    var compacted = SnapshotReader.Read(compacting);
    Check("interleaved Antigravity groups compact independently, and Codex as before",
        compacted.Count == 3 && compacted.Single(s => s.LimitId == GeminiGroup).UsedPercent == 12
        && compacted.Single(s => s.LimitId == PartnerGroup).UsedPercent == 55 && compacted.Single(s => s.Provider == "codex").UsedPercent == 6);
}
finally { Directory.Delete(agyFolder, recursive: true); }

Snapshot Agy(string limitId, double minutesAgo, double used, DateTimeOffset resets, double window = 300, string[]? series = null) =>
    new("gemini", now.AddMinutes(-minutesAgo), resets, used, 100 - used, window, ReportedWindows: [300, 10_080],
        LimitId: limitId, LimitName: limitId == PartnerGroup ? "Claude and GPT in Antigravity" : "Gemini Models", ReportedSeries: series);
string[] bothGroups = [$"{GeminiGroup}@300", $"{GeminiGroup}@10080", $"{PartnerGroup}@300", $"{PartnerGroup}@10080"];
// Group A climbs steadily; group B resets and jumps about between the same refreshes.
var groupA = new[] { Agy(GeminiGroup, 120, 10, agySoon, series: bothGroups), Agy(GeminiGroup, 60, 20, agySoon, series: bothGroups), Agy(GeminiGroup, 0, 30, agySoon, series: bothGroups) };
var groupB = new[] { Agy(PartnerGroup, 120, 90, now.AddMinutes(30), series: bothGroups), Agy(PartnerGroup, 60, 2, now.AddHours(4), series: bothGroups), Agy(PartnerGroup, 0, 70, now.AddHours(4.5), series: bothGroups) };
var groupsOnly = QuotaWindow.For("gemini", [.. groupA], now);
var together = QuotaWindow.For("gemini", [.. groupA, .. groupB], now);
Check("one model group's resets and jumps never move another group's forecast",
    together.Count == 2 && together.Single(w => w.Latest.LimitId == GeminiGroup) is { } aWindow
    && aWindow.Forecast == groupsOnly.Single().Forecast && aWindow.Latest.UsedPercent == 30 && aWindow.Forecast.ProjectedUsed is > 30);
Check("model groups list in report order, partner models included by default",
    together.Select(w => w.Latest.LimitId).SequenceEqual([GeminiGroup, PartnerGroup]));
Check("partner models can be left out", QuotaWindow.For("gemini", [.. groupA, .. groupB], now, includePartnerGroups: false) is [{ Latest.LimitId: GeminiGroup }]);
var legacyGemini = new Snapshot("gemini", now.AddMinutes(-5), agySoon, 40, 60, 300, ReportedWindows: [300, 10_080]);
var legacyWeek = new Snapshot("gemini", now.AddMinutes(-5), agyWeek, 45, 55, 10_080, ReportedWindows: [300, 10_080]);
Check("readings from before model groups still show until a grouped report arrives",
    QuotaWindow.For("gemini", [legacyGemini, legacyWeek], now).Count == 2);
var retiring = new[] { Agy(GeminiGroup, 10, 25, agySoon, series: bothGroups), Agy(GeminiGroup, 10, 30, agyWeek, 10_080, bothGroups), Agy(PartnerGroup, 10, 50, agySoon, series: bothGroups) };
var latestReport = Agy(GeminiGroup, 0, 26, agySoon, series: [$"{GeminiGroup}@300"]);
Check("the latest grouped report drops retired groups, dropped windows and ungrouped readings at once",
    QuotaWindow.For("gemini", [legacyGemini, legacyWeek, .. retiring, latestReport], now) is [{ Latest.UsedPercent: 26, Latest.LimitId: GeminiGroup }]);
Check("an ungrouped reading gives way to a grouped one as new, even without a report",
    QuotaWindow.For("gemini", [legacyGemini with { ReportedWindows = null }, Agy(GeminiGroup, 0, 26, agySoon) with { ReportedWindows = null }], now) is [{ Latest.LimitId: GeminiGroup }]);
var preRollback = new[] { Agy(GeminiGroup, 30, 20, agySoon, series: bothGroups), Agy(PartnerGroup, 30, 40, agySoon, series: bothGroups) };
var duringRollback = new Snapshot("gemini", now.AddMinutes(-5), agySoon, 33, 67, 300, ReportedWindows: [300]);
Check("a newer report without model groups (after a rollback) hides the grouped readings taken before it",
    QuotaWindow.For("gemini", [.. preRollback, duringRollback], now) is [{ Latest.LimitId: null, Latest.UsedPercent: 33 }]);
Check("the next grouped report takes over again after a rollback",
    QuotaWindow.For("gemini", [.. preRollback, duringRollback, Agy(GeminiGroup, 0, 35, agySoon, series: [$"{GeminiGroup}@300"])], now) is [{ Latest.LimitId: GeminiGroup, Latest.UsedPercent: 35 }]);
var tiedWindows = QuotaWindow.For("gemini", [Agy(GeminiGroup, 0, 40, agyWeek, 10_080, bothGroups), Agy(PartnerGroup, 0, 40, agyWeek.AddHours(-6), 10_080, bothGroups)], now);
Check("the taskbar breaks a tie in remaining on the sooner reset",
    tiedWindows.Count == 2 && tiedWindows[0].Latest.LimitId == GeminiGroup
    && QuotaWindow.ForStrip(tiedWindows, preferLongWindow: true)?.Latest.LimitId == PartnerGroup);
Check("an expired model group bucket is not shown",
    QuotaWindow.For("gemini", [Agy(GeminiGroup, 0, 100, now, series: bothGroups), Agy(PartnerGroup, 0, 20, agySoon, series: bothGroups)], now) is [{ Latest.LimitId: PartnerGroup }]);

// The taskbar shows the lowest remaining across every group, partner models included.
var stripWindows = QuotaWindow.For("gemini", [
    Agy(GeminiGroup, 0, 20, agySoon, series: bothGroups), Agy(GeminiGroup, 0, 30, agyWeek, 10_080, bothGroups),
    Agy(PartnerGroup, 0, 60, agySoon, series: bothGroups), Agy(PartnerGroup, 0, 10, agyWeek, 10_080, bothGroups)], now);
Check("the taskbar picks the lowest remaining group for each window",
    QuotaWindow.ForStrip(stripWindows, preferLongWindow: false)?.Latest is { LimitId: PartnerGroup, UsedPercent: 60 }
    && QuotaWindow.ForStrip(stripWindows, preferLongWindow: true)?.Latest is { LimitId: GeminiGroup, UsedPercent: 30 });
Check("one-quota providers keep their taskbar window",
    QuotaWindow.ForStrip(QuotaWindow.For("codex", [At(0, 20), At(0, 50, now.AddHours(2), 300)], now), true)?.Latest.WindowDurationMins == 10_080
    && QuotaWindow.ForStrip(QuotaWindow.For("codex", [At(0, 20), At(0, 50, now.AddHours(2), 300)], now), false)?.Latest.WindowDurationMins == 300
    && QuotaWindow.ForStrip(QuotaWindow.For("grok", [At(0, 11, now.AddDays(20), 43_200) with { Provider = "grok" }], now), false)?.Latest.WindowDurationMins == 43_200
    && QuotaWindow.ForStrip([], true) is null);
var live = DateTimeOffset.UtcNow;
Snapshot LiveAgy(string limitId, double used, double window, DateTimeOffset resets) =>
    new("gemini", live, resets, used, 100 - used, window, LimitId: limitId, LimitName: limitId == PartnerGroup ? "Claude and GPT in Antigravity" : "Gemini Models");
IReadOnlyList<Snapshot> trayReadings = [
    new("codex", live, live.AddHours(2), 15, 85, 300), new("codex", live, live.AddDays(3), 25, 75, 10_080),
    LiveAgy(GeminiGroup, 20, 300, live.AddHours(2)), LiveAgy(GeminiGroup, 30, 10_080, live.AddDays(3)),
    LiveAgy(PartnerGroup, 60, 300, live.AddHours(3)), LiveAgy(PartnerGroup, 10, 10_080, live.AddDays(3)),
    LiveAgy(PartnerGroup, 100, 300, live.AddMinutes(-1)) with { Timestamp = live.AddMinutes(-2), LimitId = "antigravity:spent", LimitName = "Spent" }];
var savedTrayWindow = AppSettings.Current.StripShowsLongWindow;
string longStrip, shortStrip;
try
{
    AppSettings.Current.StripShowsLongWindow = true;
    longStrip = Forecast.TrayText(trayReadings);
    AppSettings.Current.StripShowsLongWindow = false;
    shortStrip = Forecast.TrayText(trayReadings);
}
finally { AppSettings.Current.StripShowsLongWindow = savedTrayWindow; }
Check("the tray shows Antigravity's lowest active group and Codex as before",
    longStrip == "Left: Codex 75% · Gemini 70%" && shortStrip == "Left: Codex 85% · Gemini 40%");

// The forecast card follows the group most at risk, and a pin holds one group.
var antigravityInfo = ProviderInfo.All.Single(p => p.Key == "gemini");
var calmGemini = new QuotaWindow(Agy(GeminiGroup, 0, 20, agySoon), new ForecastAssessment(PaceStatus.Safe, 30, null));
var riskyPartner = new QuotaWindow(Agy(PartnerGroup, 0, 70, agySoon), new ForecastAssessment(PaceStatus.Risky, 140, 1.5));
IReadOnlyList<(ProviderInfo, IReadOnlyList<QuotaWindow>)> grouped = [(codexInfo, [calmWeek]), (antigravityInfo, [calmGemini, riskyPartner])];
Check("auto focus picks the most urgent group across providers and groups", ForecastCard.Pick(grouped, null)?.Item2.Latest.LimitId == PartnerGroup);
Check("a pinned group is kept", ForecastCard.Pick(grouped, new ForecastFocus("gemini", 300, GeminiGroup))?.Item2.Latest.LimitId == GeminiGroup);
IReadOnlyList<(ProviderInfo, IReadOnlyList<QuotaWindow>)> partnersHidden = [(codexInfo, [calmWeek]), (antigravityInfo, [calmGemini])];
Check("a pinned group that is hidden falls back to auto",
    ForecastCard.Pick(partnersHidden, new ForecastFocus("gemini", 300, PartnerGroup)) is { } fallback && fallback == ForecastCard.Pick(partnersHidden, null));
Check("the chart draws only the pinned group's readings",
    ForecastCard.Series(calmGemini, [.. groupA, Agy(PartnerGroup, 30, 50, agySoon), Agy(PartnerGroup, 0, 70, agySoon)]) is { Count: 3 } chart && chart.All(s => s.LimitId == GeminiGroup));
// A provider tab opens on its longest window unless several model groups are shown.
var riskyGeminiSession = new QuotaWindow(Agy(GeminiGroup, 0, 70, agySoon), new ForecastAssessment(PaceStatus.Risky, 140, 1.5));
var calmGeminiWeek = new QuotaWindow(Agy(GeminiGroup, 0, 30, agyWeek, 10_080), new ForecastAssessment(PaceStatus.Safe, 50, null));
IReadOnlyList<QuotaWindow> oneGroup = [riskyGeminiSession, calmGeminiWeek];
Check("with one model group shown, the Antigravity tab opens on its weekly window even when the 5h is more at risk",
    ForecastCard.Pick([(antigravityInfo, oneGroup)], null)?.Item2.Latest.WindowDurationMins == 300
    && ForecastCard.TabTarget(antigravityInfo, oneGroup) == new ForecastFocus("gemini", 10_080, GeminiGroup)
    && ForecastCard.TabTarget(codexInfo, [calmWeek]) == new ForecastFocus("codex", 10_080));
Check("with two model groups shown, the Antigravity tab opens on the group and window most at risk",
    ForecastCard.TabTarget(antigravityInfo, [calmGemini, calmGeminiWeek, riskyPartner]) == new ForecastFocus("gemini", 300, PartnerGroup));

// Alerts: each group warns and reminds on its own, named when several are shown, and hidden partner models stay quiet.
Snapshot AlertAgy(string limitId, double used, DateTimeOffset resets, double window = 300) => Agy(limitId, 0, used, resets, window, bothGroups);
IReadOnlyList<Snapshot> alertReadings = [AlertAgy(GeminiGroup, 75, now.AddHours(2)), AlertAgy(GeminiGroup, 20, agyWeek, 10_080), AlertAgy(PartnerGroup, 80, now.AddHours(2)), AlertAgy(PartnerGroup, 30, agyWeek, 10_080)];
var withPartners = new AppSettings { AlertsEnabled = true, AlertOnReset = false, ShowAntigravityPartnerModels = true };
var groupAlerts = new Alerts(AlertsFile()).Evaluate(withPartners, alertReadings, now);
Check("two groups with five-hour and weekly windows warn separately, each named",
    groupAlerts.Any(a => a.Title == "Antigravity (Gemini) 5h usage high" && a.Body == "5h usage is above 70% (now 75%).")
    && groupAlerts.Any(a => a.Title == "Antigravity (Claude & GPT) 5h usage high"));
var hiddenAlerts = new Alerts(AlertsFile()).Evaluate(new AppSettings { AlertsEnabled = true, AlertOnReset = false }, alertReadings, now);
Check("hidden partner models do not warn, and a single group keeps the plain name",
    hiddenAlerts is [{ Title: "Antigravity 5h usage high" }]);
var groupResets = new AppSettings { AlertsEnabled = true, AlertUsageWarnings = false, ShowAntigravityPartnerModels = true };
IReadOnlyList<Snapshot> resetReadings = [AlertAgy(GeminiGroup, 10, now.AddMinutes(30)), AlertAgy(GeminiGroup, 10, agyWeek, 10_080), AlertAgy(PartnerGroup, 10, now.AddMinutes(40)), AlertAgy(PartnerGroup, 10, agyWeek, 10_080)];
var reminderPath = AlertsFile();
Check("group reset reminders wait for their resets", new Alerts(reminderPath).Evaluate(groupResets, resetReadings, now).Count == 0);
var groupDue = new Alerts(reminderPath).Evaluate(groupResets, resetReadings, now.AddMinutes(41));
Check("each group's reset reminder goes on its own, named",
    groupDue.Select(a => a.Title).OrderBy(t => t, StringComparer.Ordinal).SequenceEqual(["Antigravity (Claude & GPT) expected reset is due", "Antigravity (Gemini) expected reset is due"])
    && groupDue.All(a => a.Body == "Open ReserveGauge to refresh your 5-hour usage."));
var withdrawPath = AlertsFile();
new Alerts(withdrawPath).Evaluate(groupResets, resetReadings, now);
var afterHiding = new Alerts(withdrawPath).Evaluate(new AppSettings { AlertsEnabled = true, AlertUsageWarnings = false }, resetReadings, now.AddMinutes(41));
Check("hiding partner models withdraws their reset reminders", afterHiding is [{ Title: "Antigravity (Gemini) expected reset is due" }]);

// Upgrading from a version without model groups: its alerts.json has no Labels and ungrouped keys.
string LegacyAlerts(string sent, string reminders)
{
    var file = AlertsFile();
    File.WriteAllText(file, $$"""{"Sent":{{sent}},"Reminders":{{reminders}}}""");
    return file;
}
string When(DateTimeOffset at) => JsonSerializer.Serialize(at);
var upgradeReminders = LegacyAlerts("{}", $$"""{"gemini-300-reset":{{When(now.AddMinutes(-1))}}}""");
var upgradeNow = new Alerts(upgradeReminders).Evaluate(new AppSettings { AlertsEnabled = true, AlertUsageWarnings = false }, resetReadings, now);
var upgradeLater = new Alerts(upgradeReminders).Evaluate(new AppSettings { AlertsEnabled = true, AlertUsageWarnings = false }, resetReadings, now.AddMinutes(41));
Check("an upgraded ungrouped reset reminder is withdrawn, so no duplicate or hidden-partner reminder goes",
    upgradeNow.Count == 0 && upgradeLater is [{ Title: "Antigravity expected reset is due" }]
    && !File.ReadAllText(upgradeReminders).Contains("\"gemini-300-reset\"", StringComparison.Ordinal));
// After a rollback to a version without model groups, the newest report is ungrouped: its reminder fires once due,
// even after its window has left the plan, and a leftover group reminder is withdrawn rather than firing beside it.
var rollbackDue = now.AddMinutes(-1);
IReadOnlyList<Snapshot> rollbackReadings = [
    Agy(GeminiGroup, 30, 20, rollbackDue, series: bothGroups), Agy(PartnerGroup, 30, 40, rollbackDue, series: bothGroups),
    new Snapshot("gemini", now.AddMinutes(-5), rollbackDue, 33, 67, 300, ReportedWindows: [300])];
var rollbackPath = LegacyAlerts("{}", $$"""{"gemini-300-reset":{{When(rollbackDue)}},"gemini|{{GeminiGroup}}|300-reset":{{When(rollbackDue)}}}""");
var rollbackAlerts = new Alerts(rollbackPath).Evaluate(new AppSettings { AlertsEnabled = true, AlertUsageWarnings = false }, rollbackReadings, now);
var rollbackSaved = File.ReadAllText(rollbackPath);
Check("after a rollback the ungrouped reset reminder still fires once due, and a leftover group reminder is withdrawn",
    QuotaWindow.For("gemini", rollbackReadings, now).Count == 0
    && rollbackAlerts is [{ Title: "Antigravity expected reset is due" }]
    && rollbackSaved.Contains($"\"gemini-300-reset-{rollbackDue.ToUnixTimeSeconds()}\"", StringComparison.Ordinal)
    && !rollbackSaved.Contains($"{GeminiGroup}|300-reset", StringComparison.Ordinal));
var sharedReset = now.AddHours(2);
var upgradeWarnings = LegacyAlerts($$"""{"gemini-300-{{sharedReset.ToUnixTimeSeconds()}}-usage":{{When(sharedReset)}}}""", "{}");
var afterUpgrade = new Alerts(upgradeWarnings).Evaluate(withPartners, alertReadings, now);
Check("a warning sent before the upgrade is not sent again for either group",
    !afterUpgrade.Any(a => a.Title.EndsWith("5h usage high", StringComparison.Ordinal)));
var sharedPath = AlertsFile();
var sharedFirst = new Alerts(sharedPath).Evaluate(withPartners, alertReadings, now);
var sharedAgain = new Alerts(sharedPath).Evaluate(withPartners, alertReadings, now.AddMinutes(1));
Check("two groups sharing a reset each warn once, without recording an ungrouped key that holds the other back",
    sharedFirst.Count(a => a.Title.EndsWith("5h usage high", StringComparison.Ordinal)) == 2 && sharedAgain.Count == 0
    && !File.ReadAllText(sharedPath).Contains("\"gemini-300-", StringComparison.Ordinal));
var pipeGroup = AntigravityGroup.LimitId("|||");
var pipePath = AlertsFile();
IReadOnlyList<Snapshot> pipeResets = [new("gemini", now, now.AddMinutes(10), 10, 90, 300, ReportedWindows: [300], LimitId: pipeGroup, LimitName: "|||", ReportedSeries: [$"{pipeGroup}@300"])];
new Alerts(pipePath).Evaluate(groupResets, pipeResets, now);
Check("a punctuation-only Antigravity group name gets a separator-safe limit id whose reset reminder still fires",
    pipeGroup == "antigravity:group-7c7c7c" && !pipeGroup.Contains('|') && !pipeGroup.Contains('@')
    && new Alerts(pipePath).Evaluate(groupResets, pipeResets, now.AddMinutes(11)) is [{ Title: "Antigravity expected reset is due" }]);

// A fetched reply is written only while nothing has changed under it.
Check("a reply is written when the history, demo mode and provider are unchanged", DashboardWindow.CanPersist(3, 3, demoMode: false, providerEnabled: true));
Check("a reply fetched before a history reset is not written after it", !DashboardWindow.CanPersist(3, 4, demoMode: false, providerEnabled: true));
Check("a reply is not written in demo mode or after its provider is switched off",
    !DashboardWindow.CanPersist(3, 3, demoMode: true, providerEnabled: true) && !DashboardWindow.CanPersist(3, 3, demoMode: false, providerEnabled: false));

// Recommendations name the group that needs attention, even when it is listed second.
var safeGeminiWeek = new QuotaWindow(Agy(GeminiGroup, 0, 20, agyWeek, 10_080), new ForecastAssessment(PaceStatus.Safe, 50, null));
var riskyPartnerWeek = new QuotaWindow(Agy(PartnerGroup, 0, 60, agyWeek, 10_080), new ForecastAssessment(PaceStatus.Risky, 130, 30));
var groupAdvice = Recommendations.For([(antigravityInfo, [safeGeminiWeek, riskyPartnerWeek])], now);
Check("advice follows the most urgent Antigravity group and names it",
    groupAdvice is [{ Status: PaceStatus.Risky, Provider: "Google Antigravity (Claude & GPT)" } groupLine] && groupLine.Message.StartsWith("Google Antigravity (Claude & GPT) weekly", StringComparison.Ordinal));

// The cross-provider hint compares providers, never one Antigravity group with the other.
var calmGeminiSession = new QuotaWindow(Agy(GeminiGroup, 0, 10, agySoon), new ForecastAssessment(PaceStatus.Safe, 30, null));
var riskyPartnerSession = new QuotaWindow(Agy(PartnerGroup, 0, 60, agySoon), new ForecastAssessment(PaceStatus.Risky, 120, null));
var calmCodexSession = new QuotaWindow(At(0, 5, now.AddHours(2), 300), new ForecastAssessment(PaceStatus.Safe, 20, null));
var antigravityAlone = Recommendations.For([(antigravityInfo, [calmGeminiSession, riskyPartnerSession])], now);
var acrossProviders = Recommendations.For([(codexInfo, [calmCodexSession]), (antigravityInfo, [calmGeminiSession, riskyPartnerSession])], now);
Check("Antigravity never recommends itself for headroom against its own other group",
    antigravityAlone is [{ Status: PaceStatus.Risky, Message: "Google Antigravity (Claude & GPT) 5h is risky. Lower effort or switch provider for routine edits." }]
    && !antigravityAlone.Any(a => a.Message.Contains("headroom", StringComparison.Ordinal)));
Check("another provider with headroom is suggested when an Antigravity group is risky",
    acrossProviders.Any(a => a.Message == $"{codexInfo.Name} has more headroom right now. Consider it for routine edits.")
    && acrossProviders.Any(a => a.Provider == "Google Antigravity (Claude & GPT)" && a.Status == PaceStatus.Risky)
    && !acrossProviders.Any(a => a.Message.StartsWith("Google Antigravity has more headroom", StringComparison.Ordinal)));

// The backtest scores each model group on its own history.
var closedA = Enumerable.Range(0, 168).Select(h => new Snapshot("gemini", closedReset.AddHours(-h), closedReset, (168 - h) * 0.5, 100 - (168 - h) * 0.5, 10_080, LimitId: GeminiGroup, LimitName: "Gemini Models")).ToList();
var closedB = Enumerable.Range(0, 168).Select(h => new Snapshot("gemini", closedReset.AddHours(-h), closedReset, (168 - h) * 0.25, 100 - (168 - h) * 0.25, 10_080, LimitId: PartnerGroup, LimitName: "Claude and GPT in Antigravity")).ToList();
var groupScores = ForecastBacktest.Evaluate([.. closedA, .. closedB], now).Scores.Where(s => s.Method == "since window opened").ToList();
Check("two model groups are backtested apart, with no error from each other's pace",
    groupScores.Select(s => s.Provider).OrderBy(p => p, StringComparer.Ordinal).SequenceEqual(["gemini (Claude and GPT in Antigravity)", "gemini (Gemini Models)"])
    && groupScores.All(s => s.Checkpoints == 3 && s.MeanAbsoluteError < 1e-6));

// Settings: off by default, kept by a save, and an older file without it loads cleanly.
var partnerSettings = Path.Combine(appData, "partner-settings.json");
Check("partner models are hidden by default and the choice survives a save",
    !new AppSettings().ShowAntigravityPartnerModels && new AppSettings { ShowAntigravityPartnerModels = true }.Save(partnerSettings)
    && AppSettings.Load(partnerSettings).ShowAntigravityPartnerModels);

// Export and diagnostics carry the model group.
var groupExport = Path.Combine(appData, "groups.csv");
var exportedGroups = HistoryTools.ExportCsv([Agy(GeminiGroup, 0, 15, agySoon) with { LimitName = "Models, \"beta\"" }], groupExport);
Check("the CSV export names the model group, quoted where it needs to be",
    exportedGroups && File.ReadAllLines(groupExport)[1].EndsWith(",high,antigravity:gemini-models,\"Models, \"\"beta\"\"\"", StringComparison.Ordinal));
var groupDiagnostics = HistoryTools.Diagnostics(new AppSettings(), [AlertAgy(GeminiGroup, 20, agySoon), AlertAgy(PartnerGroup, 40, agySoon)], new Dictionary<string, string>(), now);
Check("diagnostics list each model group and mark hidden partner models",
    groupDiagnostics.Contains("antigravity partner models: off", StringComparison.Ordinal)
    && groupDiagnostics.Contains("Gemini Models 5h used 20%", StringComparison.Ordinal)
    && groupDiagnostics.Contains("Claude and GPT in Antigravity (hidden) 5h used 40%", StringComparison.Ordinal));

// The WPF elements a page draws, read through the logical tree so nothing needs to be on screen.
static IEnumerable<System.Windows.DependencyObject> Elements(System.Windows.DependencyObject root) =>
    new[] { root }.Concat(System.Windows.LogicalTreeHelper.GetChildren(root).OfType<System.Windows.DependencyObject>().SelectMany(Elements));
static List<string> Texts(IEnumerable<System.Windows.DependencyObject> elements) =>
    elements.OfType<System.Windows.Controls.TextBlock>().Select(t => t.Text).ToList();
static List<string> Buttons(IEnumerable<System.Windows.DependencyObject> elements) =>
    elements.OfType<System.Windows.Controls.Button>().Select(b => b.Content as string).OfType<string>().ToList();
static List<string> Segments(IEnumerable<System.Windows.DependencyObject> elements, string group) =>
    elements.OfType<System.Windows.Controls.RadioButton>().Where(r => r.GroupName == group).Select(r => r.Content as string).OfType<string>().ToList();

// Resetting the history mid-refresh queues one follow-up run, and the superseded run neither alerts nor draws.
var gate = new RefreshGate();
var idleReset = gate.Reset();
gate.Start();
var midReset = gate.Reset();
var supersededRun = gate.Finish();
gate.Start();
var followUpRun = gate.Finish();
Check("a reset mid-refresh queues a follow-up and skips the superseded run's alerts and drawing",
    idleReset && !midReset && supersededRun == (true, false) && followUpRun == (false, true) && !gate.Running);

// Demo mode shows example data and never writes to, or replaces, the saved history.
var realLine = $$$"""{"provider":"codex","timestamp":"{{{DateTimeOffset.UtcNow.AddMinutes(-5):o}}}","resetAt":"{{{DateTimeOffset.UtcNow.AddHours(3):o}}}","usedPercent":12,"remainingPercent":88,"windowDurationMins":300}""";
var storedHistory = Path.Combine(appData, "snapshots.ndjson");
File.WriteAllText(storedHistory, realLine + "\n");
var before = File.ReadAllBytes(storedHistory);
var filesBefore = Directory.GetFiles(appData).Length;
var demoChecks = new List<(string, bool)>();
var stripShowedLongWindow = AppSettings.Current.StripShowsLongWindow;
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
        var demoNow = DateTimeOffset.UtcNow;
        var visibleGroups = QuotaWindow.For("gemini", shown, demoNow, includePartnerGroups: AppSettings.Current.ShowAntigravityPartnerModels);
        var geminiWeek = visibleGroups.SingleOrDefault(w => w.Latest.WindowDurationMins == 10_080);
        demoChecks.Add(("the demo's Gemini Models week forecasts from its usual pattern, and partner models are hidden by default",
            !AppSettings.Current.ShowAntigravityPartnerModels && visibleGroups.Count == 2 && visibleGroups.All(w => w.Latest.LimitId == "antigravity:gemini-models")
            && geminiWeek?.Forecast is { Basis: ForecastBasis.UsualPattern, EvidenceStart: not null }
            && Scenarios.For("gemini", geminiWeek, null, false, demoNow).Count == 0));
        // The taskbar watches every group; by default it must show the same Gemini figures as the card.
        var everyGroup = QuotaWindow.For("gemini", shown, demoNow, includePartnerGroups: true);
        var visibleSession = visibleGroups.SingleOrDefault(w => w.Latest.WindowDurationMins == 300);
        demoChecks.Add(("by default the demo's taskbar and Antigravity card show the same group and figures",
            geminiWeek is not null && visibleSession is not null
            && QuotaWindow.ForStrip(everyGroup, preferLongWindow: true)?.Latest is { } stripWeek
            && stripWeek.LimitId == geminiWeek.Latest.LimitId && stripWeek.UsedPercent == geminiWeek.Latest.UsedPercent
            && QuotaWindow.ForStrip(everyGroup, preferLongWindow: false)?.Latest is { } stripSession
            && stripSession.LimitId == visibleSession.Latest.LimitId && stripSession.UsedPercent == visibleSession.Latest.UsedPercent));
        // Antigravity stays calm, so the default forecast opens on Claude's week while the taskbar and card agree on Gemini Models.
        var demoCards = ProviderInfo.All.Select(p => (p, QuotaWindow.For(p.Key, shown, demoNow, includePartnerGroups: false))).ToList();
        demoChecks.Add(("the demo's Antigravity windows are all on pace, and the default forecast opens on Claude's week",
            everyGroup.Count == 4 && everyGroup.All(w => w.Forecast.Status == PaceStatus.Safe)
            && everyGroup.Where(w => w.Latest.WindowDurationMins == 10_080).All(w => w.Forecast.Basis == ForecastBasis.UsualPattern)
            && QuotaWindow.ForStrip(everyGroup, preferLongWindow: false)?.Latest.LimitId == "antigravity:gemini-models"
            && QuotaWindow.ForStrip(everyGroup, preferLongWindow: true)?.Latest.LimitId == "antigravity:gemini-models"
            && ForecastCard.Pick(demoCards, null) is { Item1.Key: "claude", Item2.Latest.WindowDurationMins: 10_080 }));
        AppSettings.Current.ShowAntigravityPartnerModels = true;
        var allGroups = QuotaWindow.For("gemini", shown, demoNow, includePartnerGroups: true);
        var partnerWeek = allGroups.SingleOrDefault(w => w.Latest.IsPartnerGroup && w.Latest.WindowDurationMins == 10_080);
        demoChecks.Add(("switching partner models on shows both demo groups, each with its own forecast",
            allGroups.Select(w => w.Latest.LimitId).Distinct().Count() == 2 && allGroups.Count == 4 && partnerWeek?.Forecast.Basis == ForecastBasis.UsualPattern));
        AppSettings.Current.ShowAntigravityPartnerModels = false;
        demoChecks.Add(("demo mode cannot export history", !dashboard.ExportHistory(Path.Combine(appData, "demo-export.csv"))));
        demoChecks.Add(("demo mode cannot reset history", !dashboard.ResetHistory()));
        demoChecks.Add(("demo mode leaves the saved history, usage cache and alert record untouched",
            File.ReadAllBytes(storedHistory).AsSpan().SequenceEqual(before) && Directory.GetFiles(appData).Length == filesBefore));
        // Last, since opening settings reads the saved history and so takes its lock file.
        AppSettings.Current.ShowAntigravityPartnerModels = true;
        var geminiInfo = ProviderInfo.All.Single(p => p.Key == "gemini");
        var groupedCards = new List<(ProviderInfo, IReadOnlyList<QuotaWindow>)> { (geminiInfo, allGroups) };
        var autoCard = Elements(ForecastCard.Build(groupedCards, shown, null, _ => { })).ToList();
        var groupPills = Segments(autoCard, "forecast-group");
        demoChecks.Add(("the forecast card offers one pill per model group and one per window of the group on show",
            groupPills.SequenceEqual(["Gemini", "Claude & GPT"]) && Segments(autoCard, "forecast-window").SequenceEqual(["5h", "7d"])
            && Texts(autoCard).Any(t => t.StartsWith("Google Antigravity ", StringComparison.Ordinal))
            && Texts(autoCard).Contains("Auto · most at risk") && !Buttons(autoCard).Contains("Auto")));
        var pinnedCard = Elements(ForecastCard.Build(groupedCards, shown, new ForecastFocus("gemini", 10_080, "antigravity:gemini-models"), _ => { })).ToList();
        demoChecks.Add(("a pinned group shows the Auto button, not the auto badge",
            Buttons(pinnedCard).Contains("Auto") && !Texts(pinnedCard).Contains("Auto · most at risk")));
        var visibleCards = new List<(ProviderInfo, IReadOnlyList<QuotaWindow>)> { (geminiInfo, visibleGroups) };
        var stalePin = Elements(ForecastCard.Build(visibleCards, shown, new ForecastFocus("gemini", 10_080, AntigravityGroup.PartnerId), _ => { })).ToList();
        demoChecks.Add(("a pin on a hidden partner group shows as auto, not pinned",
            Texts(stalePin).Contains("Auto · most at risk") && !Buttons(stalePin).Contains("Auto") && Segments(stalePin, "forecast-group").Count == 0));
        var shownDashboard = new DashboardWindow();
        var dashboardTexts = Texts(Elements(shownDashboard).ToList());
        demoChecks.Add(("the Antigravity card heads each model group with its full name",
            dashboardTexts.Contains("Gemini Models") && dashboardTexts.Contains(AntigravityGroup.PartnerName)));
        AppSettings.Current.StripShowsLongWindow = true;
        var stripTips = Elements(StripWindow.Cells(shown)).OfType<System.Windows.FrameworkElement>().Select(e => e.ToolTip as string).OfType<string>().ToList();
        var compactTips = Elements(StripWindow.Cells(shown, size: StripSize.Compact)).OfType<System.Windows.FrameworkElement>().Select(e => e.ToolTip as string).OfType<string>().ToList();
        var partnerLow = Elements(StripWindow.Cells([.. shown.Where(s => s.Provider != "gemini"),
            new Snapshot("gemini", demoNow, demoNow.AddDays(3), 20, 80, 10_080, LimitId: "antigravity:gemini-models", LimitName: "Gemini Models"),
            new Snapshot("gemini", demoNow, demoNow.AddDays(3), 60, 40, 10_080, LimitId: AntigravityGroup.PartnerId, LimitName: AntigravityGroup.PartnerName)]))
            .OfType<System.Windows.FrameworkElement>().Select(e => e.ToolTip as string).OfType<string>().ToList();
        demoChecks.Add(("the taskbar tooltip names the group shown briefly, without repeating Antigravity",
            stripTips.Any(t => t.StartsWith("Google Antigravity · Gemini", StringComparison.Ordinal))
            && compactTips.Any(t => t.StartsWith("Google Antigravity (Gemini): ", StringComparison.Ordinal))
            && partnerLow.Any(t => t.StartsWith("Google Antigravity · Claude & GPT", StringComparison.Ordinal))
            && !stripTips.Concat(compactTips).Concat(partnerLow).Any(t => t.Contains("in Antigravity", StringComparison.Ordinal))));
        shownDashboard.OpenSettings();
        demoChecks.Add(("the dashboard and settings draw with both model groups shown", shownDashboard.CurrentTrayText().StartsWith("Demo · ", StringComparison.Ordinal)));
        shownDashboard.Close();
        AppSettings.Current.ShowAntigravityPartnerModels = false;
        AppSettings.Current.DemoMode = false;
        demoChecks.Add(("turning demo mode off shows the saved readings again", dashboard.ReadSnapshots() is [{ Provider: "codex", UsedPercent: 12 }]));
    }
    catch (Exception exception) { demoChecks.Add(($"demo dashboard ran ({exception.GetType().Name}: {exception.Message})", false)); }
    finally { AppSettings.Current.DemoMode = false; AppSettings.Current.ShowAntigravityPartnerModels = false; AppSettings.Current.StripShowsLongWindow = stripShowedLongWindow; }
});
sta.SetApartmentState(ApartmentState.STA);
sta.Start();
sta.Join();
foreach (var (name, passed) in demoChecks) { Check(name, passed); }
Check("the demo dashboard checks ran", demoChecks.Count == 17);

// The Start menu entry, in a scratch folder: written once, left alone when right, and moved when the app moves.
StartMenu.Folder = Path.Combine(appData, "Programs");
var oldCopy = Path.Combine(appData, "old", "ReserveGauge.exe");
var newCopy = Path.Combine(appData, "new", "ReserveGauge.exe");
var made = StartMenu.Ensure(oldCopy);
Check("a missing Start menu entry is created for the app", made && string.Equals(StartMenu.Target(StartMenu.ShortcutPath), oldCopy, StringComparison.OrdinalIgnoreCase));
Check("a correct Start menu entry is left alone", !StartMenu.Ensure(oldCopy));
Check("the Start menu entry follows the app to a new folder", StartMenu.Ensure(newCopy) && string.Equals(StartMenu.Target(StartMenu.ShortcutPath), newCopy, StringComparison.OrdinalIgnoreCase));

// Reset times and saved resets. A fixed zone and culture, so the checks do not depend on this PC's settings.
var gb = System.Globalization.CultureInfo.GetCultureInfo("en-GB");
var us = System.Globalization.CultureInfo.GetCultureInfo("en-US");
var utc = TimeZoneInfo.Utc;
var plusTwo = TimeZoneInfo.CreateCustomTimeZone("rg-test+2", TimeSpan.FromHours(2), "UTC+2", "UTC+2");
var monday = new DateTimeOffset(2026, 6, 8, 10, 0, 0, TimeSpan.Zero); // Monday 8 June 2026
string ResetWhen(DateTimeOffset at, System.Globalization.CultureInfo? culture = null, TimeZoneInfo? zone = null, DateTimeOffset? from = null) =>
    ResetTimes.When(at, from ?? monday, zone ?? utc, culture ?? gb);
Check("a reset later today reads \"21:00 today\"", ResetWhen(monday.AddHours(11)) == "21:00 today");
Check("a reset tomorrow reads \"21:00 tomorrow\"", ResetWhen(monday.AddHours(35)) == "21:00 tomorrow");
Check("a reset within the next 7 days reads \"Wed 21:00\"", ResetWhen(monday.AddHours(59)) == "Wed 21:00");
Check("a reset 7 or more days ahead reads \"Mon 15 Jun 09:00\" and \"Wed 17 Jun 21:00\"",
    ResetWhen(new DateTimeOffset(2026, 6, 15, 9, 0, 0, TimeSpan.Zero)) == "Mon 15 Jun 09:00" && ResetWhen(new DateTimeOffset(2026, 6, 17, 21, 0, 0, TimeSpan.Zero)) == "Wed 17 Jun 21:00");
Check("a 12-hour locale reads \"9:00 PM today\"", ResetWhen(monday.AddHours(11), us) == "9:00 PM today");
Check("today and tomorrow follow calendar days, not 24 hours",
    ResetWhen(new DateTimeOffset(2026, 6, 9, 0, 10, 0, TimeSpan.Zero), from: new DateTimeOffset(2026, 6, 8, 23, 50, 0, TimeSpan.Zero)) == "00:10 tomorrow");
Check("a reset a moment either side of the minute shows the same time",
    ResetWhen(new DateTimeOffset(2026, 6, 8, 20, 59, 59, 769, TimeSpan.Zero)) == "21:00 today" && ResetWhen(new DateTimeOffset(2026, 6, 8, 21, 0, 0, 351, TimeSpan.Zero)) == "21:00 today"
    && ResetTimes.Expiry(new DateTimeOffset(2026, 7, 12, 14, 29, 59, 900, TimeSpan.Zero), utc, gb) == "12 Jul 14:30");
Check("otherwise a time is cut to the minute, as the account pages show it, so an expiry never reads later than it is",
    ResetTimes.Expiry(new DateTimeOffset(2026, 12, 12, 22, 22, 46, 873, TimeSpan.Zero), utc, gb) == "12 Dec 22:22"
    && ResetTimes.Expiry(new DateTimeOffset(2026, 12, 26, 5, 54, 58, 203, TimeSpan.Zero), utc, gb) == "26 Dec 05:54");
Check("times are local: 23:30 UTC is 01:30 tomorrow at UTC+2", ResetWhen(monday.AddHours(13.5), zone: plusTwo) == "01:30 tomorrow");

var expectedExpiry = new DateTimeOffset(2026, 7, 12, 2, 9, 32, TimeSpan.Zero);
bool SameSecond(DateTimeOffset? at) => at is { } a && a.ToUnixTimeSeconds() == expectedExpiry.ToUnixTimeSeconds();
Check("expiry times parse with 0, 1, 6 and 9 decimal places and with an offset",
    SameSecond(ResetTimes.ParseIso("2026-07-12T02:09:32Z")) && SameSecond(ResetTimes.ParseIso("2026-07-12T02:09:32.3Z"))
    && SameSecond(ResetTimes.ParseIso("2026-07-12T02:09:32.344458Z")) && SameSecond(ResetTimes.ParseIso("2026-07-12T02:09:32.123456789Z"))
    && SameSecond(ResetTimes.ParseIso("2026-07-12T04:09:32.5+02:00")));
Check("an unreadable or missing expiry is null", ResetTimes.ParseIso("soon") is null && ResetTimes.ParseIso(null) is null && ResetTimes.ParseIso("") is null);

BankedResets? CodexBanked(string json) { using var d = JsonDocument.Parse(json); return BankedResets.ParseCodex(d.RootElement); }
BankedResets? ClaudeBanked(string json, DateTimeOffset at) { using var d = JsonDocument.Parse(json); return BankedResets.ParseClaude(d.RootElement, at); }
var codexCredits = CodexBanked("""
    {"credits":[{"status":"available","expires_at":"2026-07-28T09:00:00.1Z"},{"status":"used","expires_at":"2026-06-01T00:00:00Z"},
    {"status":"available","expires_at":"2026-07-12T14:30:00.344458Z"},{"status":"expired","expires_at":"2026-05-01T00:00:00Z"},{"expires_at":"2026-06-02T00:00:00Z"}]}
    """);
Check("Codex keeps only available credits, counts them without available_count, and sorts expiries soonest first",
    codexCredits is { Count: 2, Grants: [{ ExpiresAt: { } creditSoonest }, { ExpiresAt: { } creditLater }] } && creditSoonest < creditLater && creditSoonest.Day == 12 && creditLater.Day == 28);
Check("the saved-reset line reads in local time, as the Mac words it",
    codexCredits?.Line(utc, gb) == "Resets banked: 2 · expires 12 Jul 14:30, 28 Jul 09:00"
    && codexCredits?.Line(plusTwo, gb) == "Resets banked: 2 · expires 12 Jul 16:30, 28 Jul 11:00");
Check("Codex's available_count wins over the listed credits", CodexBanked("""{"available_count":3,"credits":[{"status":"available","expires_at":"2026-07-12T14:30:00Z"}]}""") is { Count: 3, Grants.Count: 1 });
Check("no saved resets shows no line", CodexBanked("""{"credits":[{"status":"used","expires_at":"2026-07-12T14:30:00Z"}]}""")?.Line(utc, gb) is null
    && CodexBanked("""{"available_count":0}""")?.Line(utc, gb) is null && CodexBanked("[]") is null);

var claudeAt = new DateTimeOffset(2026, 7, 1, 12, 0, 0, TimeSpan.Zero);
var claudeGrants = ClaudeBanked("""
    {"seven_day":{"utilization":5,"resets_at":"2026-07-03T00:00:00Z"},"cedar_ember":{"eligible":true,"grants":[
    {"resets_left":1,"ends_at":"2026-07-28T09:00:00Z"},{"resets_left":0,"ends_at":"2026-07-05T00:00:00Z"},{"resets_left":2,"ends_at":"2026-07-12T14:30:00.5Z"},
    {"resets_left":1,"ends_at":null},{"resets_left":3,"ends_at":"2026-06-30T00:00:00Z"},{"resets_left":"1","ends_at":"2026-07-20T00:00:00Z"}]}}
    """, claudeAt);
Check("Claude keeps grants with resets left that have not expired, soonest first and never-expiring last",
    claudeGrants is { Count: 4, Grants: [{ Count: 2, ExpiresAt: { Day: 12 } }, { Count: 1, ExpiresAt: { Day: 28 } }, { Count: 1, ExpiresAt: null }] });
Check("a Claude grant line shows each grant's resets and a grant that never expires",
    claudeGrants?.Line(utc, gb) == "Resets banked: 4 · expires 12 Jul 14:30 ×2, 28 Jul 09:00, no expiry");
Check("Claude saved resets are used only when eligible is true",
    ClaudeBanked("""{"cedar_ember":{"eligible":false,"grants":[{"resets_left":1,"ends_at":null}]}}""", claudeAt) is null
    && ClaudeBanked("""{"cedar_ember":{"grants":[{"resets_left":1,"ends_at":null}]}}""", claudeAt) is null
    && ClaudeBanked("""{"seven_day":{"utilization":5}}""", claudeAt) is null);
Check("an eligible Claude account with no grants left shows no line",
    ClaudeBanked("""{"cedar_ember":{"eligible":true,"grants":[{"resets_left":0,"ends_at":null}]}}""", claudeAt) is { Count: 0 } empty && empty.Line(utc, gb) is null);

var store = new BankedResetStore();
var grantsA = new BankedResets(1, [new BankedGrant(null, 1)]);
store.Apply("account-a", "account-a", grantsA, succeeded: true);
Check("saved resets show for the account they were read for", store.For("account-a") == grantsA);
Check("another account never sees them, and they stay cleared after switching back", store.For("account-b") is null && store.For("account-a") is null);
store.Apply("account-a", "account-a", grantsA, succeeded: true);
store.Apply("account-a", "account-a", null, succeeded: false);
Check("a failed fetch clears them", store.For("account-a") is null);
store.Apply("account-a", "account-b", grantsA, succeeded: true);
Check("a reply read while the sign-in changed is not kept", store.For("account-a") is null && store.For("account-b") is null);
store.Apply(null, null, grantsA, succeeded: true);
Check("without a known account nothing is shown", store.For(null) is null);

(string Token, string Account, string Key)? CodexKey(string json) { using var d = JsonDocument.Parse(json); return Banked.CodexAuth(d.RootElement); }
Check("the Codex account key is the account id, or a token hash that does not hold the token",
    CodexKey("""{"tokens":{"access_token":"tok-123","account_id":"acct-9"}}""") is { Key: "account:acct-9" }
    && CodexKey("""{"tokens":{"access_token":"tok-123"}}""") is { Key: var hashed } && hashed.StartsWith("token:", StringComparison.Ordinal) && !hashed.Contains("tok-123")
    && CodexKey("""{"tokens":{}}""") is null);
string? ClaudeKey(string json) { using var d = JsonDocument.Parse(json); return Banked.ClaudeAccount(d.RootElement); }
Check("the Claude account key changes with the account or organisation",
    ClaudeKey("""{"oauthAccount":{"accountUuid":"u1","organizationUuid":"o1"}}""") == "u1/o1"
    && ClaudeKey("""{"oauthAccount":{"accountUuid":"u1","organizationUuid":"o2"}}""") == "u1/o2"
    && ClaudeKey("""{"oauthAccount":{}}""") is null && ClaudeKey("{}") is null);

Directory.Delete(appData, recursive: true);
Console.WriteLine(failures == 0 ? "All checks passed." : $"{failures} check(s) failed.");
return failures == 0 ? 0 : 1;
