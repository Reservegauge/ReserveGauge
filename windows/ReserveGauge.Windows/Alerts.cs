using System.Globalization;
using System.IO;
using System.Text.Json;

namespace ReserveGauge.Windows;

internal sealed record Alert(string Title, string Body);

/// <summary>The Mac's alerts (Notifications/NotificationManager.swift and ResetReminderScheduler.swift), shown as Windows
/// notifications. What has been sent and which reset reminders are due are saved beside the settings, so a restart
/// never repeats one. Unlike the Mac's 30-minute cooldown, each warning goes once per quota window and reset.</summary>
internal sealed class Alerts(string path)
{
    // The Mac's NotificationThresholds defaults.
    internal const double SessionUsageAbove = 70, SessionForecastAbove = 90, LongProjectedAbove = 100, LongPaceAbovePoints = 10;
    internal static readonly TimeSpan SessionRunOutLead = TimeSpan.FromMinutes(60);
    /// <summary>A long window warns of a run-out only when it comes more than this long before the reset.</summary>
    internal static readonly TimeSpan LongRunOutMargin = TimeSpan.FromHours(18);
    /// <summary>A reset reminder still goes this long after the reset; one missed while the app was closed does not.</summary>
    internal static readonly TimeSpan ReminderGrace = TimeSpan.FromMinutes(15);

    private sealed class State
    {
        /// <summary>Alert key to the reset of the window it was about, which says when the key can be forgotten.</summary>
        public Dictionary<string, DateTimeOffset> Sent { get; set; } = [];
        /// <summary>Reset reminders waiting for their window's reset: provider and window to the expected reset.</summary>
        public Dictionary<string, DateTimeOffset> Reminders { get; set; } = [];
        /// <summary>A reminder's short Antigravity model group name ("Gemini"), kept only where the title needs it.</summary>
        public Dictionary<string, string> Labels { get; set; } = [];
    }

    internal static Alerts Default() => new(AppData.File("alerts.json"));

    /// <summary>Read once and kept, so a failed save cannot make the next check forget what was sent.</summary>
    private State? state;

    /// <summary>The alerts to show now, recorded as sent. Muted (master switch off, demo mode or snoozed) sends nothing
    /// and drops the reset reminders, as the Mac replaces its plan with an empty one.</summary>
    internal List<Alert> Evaluate(AppSettings settings, IReadOnlyList<Snapshot> snapshots, DateTimeOffset now)
    {
        var state = this.state ??= Load();
        var before = JsonSerializer.Serialize(state);
        var alerts = new List<Alert>();
        var muted = !settings.AlertsEnabled || settings.DemoMode || settings.AlertsSnoozed(now);
        var enabled = ProviderInfo.All.Where(p => settings.For(p.Key).Enabled).ToList();
        var windows = enabled.SelectMany(p => QuotaWindow.For(p.Key, snapshots, now, settings.ShowAntigravityPartnerModels).Select(w => (Provider: p, Window: w))).ToList();
        // Antigravity's model groups each alert on their own; the group is named when more than one is shown, or for partner models.
        var visibleGroups = enabled.ToDictionary(p => p.Key, p => windows.Where(w => w.Provider.Key == p.Key && w.Window.Latest.LimitId is not null)
            .Select(w => w.Window.Latest.LimitId).Distinct().Count());
        bool NamesGroup(ProviderInfo provider, Snapshot latest) => latest.LimitName is { Length: > 0 } && (visibleGroups[provider.Key] > 1 || latest.IsPartnerGroup);

        if (muted || !settings.AlertOnReset) { state.Reminders.Clear(); state.Labels.Clear(); }
        else
        {
            var planned = new Dictionary<string, (ProviderInfo Provider, Snapshot Latest)>();
            foreach (var (provider, window) in windows) { planned.TryAdd(ReminderId(provider.Key, window.Latest), (provider, window.Latest)); }
            // Whether each provider's newest report has model groups; null before its first reading.
            var latestGrouped = enabled.ToDictionary(p => p.Key, p =>
            {
                var latestTime = snapshots.Where(s => s.Provider == p.Key).Select(s => (DateTimeOffset?)s.Timestamp).Max();
                return latestTime is { } t ? snapshots.Any(s => s.Provider == p.Key && s.Timestamp == t && s.LimitId is { Length: > 0 }) : (bool?)null;
            });
            foreach (var (id, due) in state.Reminders.ToList())
            {
                var parsed = ParseReminder(id);
                var provider = parsed is { } p ? enabled.FirstOrDefault(e => e.Key == p.Provider) : null;
                state.Labels.TryGetValue(id, out var label);
                // A reading taken before the reset was due that shows a different reset means the window reset early or
                // moved: withdraw the stale reminder. One taken after it is just the next window, and the reminder stands.
                // A hidden partner model group's reminder goes too. Once the newest report has model groups, one saved by a
                // version without them goes even inside the grace after it was due: it may belong to the partner group, now
                // hidden by default, and each shown group keeps its own. After a rollback to a version without groups, the
                // newest report has none, so leftover group reminders go and only the ungrouped one can fire.
                if (provider is null || parsed is not { } reminder
                    || !planned.ContainsKey(id) && latestGrouped[provider.Key] is { } grouped && grouped == (reminder.LimitId is null)
                    || reminder.LimitId is { } hiddenId && !settings.ShowAntigravityPartnerModels
                        && (AntigravityGroup.IsPartner(hiddenId, label) || label == AntigravityGroup.PartnerShortName)
                    || planned.TryGetValue(id, out var current) && current.Latest.ResetAt != due && current.Latest.Timestamp < due)
                {
                    state.Reminders.Remove(id);
                    state.Labels.Remove(id);
                    continue;
                }
                if (due > now) { continue; }
                state.Reminders.Remove(id);
                state.Labels.Remove(id);
                var key = $"{id}-{due.ToUnixTimeSeconds()}";
                if (now - due > ReminderGrace || !state.Sent.TryAdd(key, due)) { continue; }
                if (label is null && reminder.LimitId is { } limitId && (visibleGroups[provider.Key] > 1 || AntigravityGroup.IsPartner(limitId, null)))
                {
                    label = snapshots.Where(s => s.Provider == provider.Key && s.LimitId == limitId).MaxBy(s => s.Timestamp) is { LimitName: { Length: > 0 } } named
                        ? AntigravityGroup.ShortName(named.LimitName, limitId) : null;
                }
                var name = label is { Length: > 0 } ? $"{provider.DashboardName} ({label})" : provider.DashboardName;
                alerts.Add(new($"{name} expected reset is due", $"Open ReserveGauge to refresh your {ResetName(reminder.Minutes)} usage."));
            }
            foreach (var (id, (provider, latest)) in planned)
            {
                state.Reminders[id] = latest.ResetAt;
                if (NamesGroup(provider, latest)) { state.Labels[id] = AntigravityGroup.ShortName(latest.LimitName, latest.LimitId); } else { state.Labels.Remove(id); }
            }
        }

        if (!muted && settings.AlertUsageWarnings)
        {
            foreach (var (provider, window) in windows)
            {
                var latest = window.Latest;
                var reset = latest.ResetAt.ToUnixTimeSeconds();
                var legacySeries = $"{provider.Key}-{latest.WindowDurationMins:0}";
                var series = latest.LimitId is { Length: > 0 } limitId ? $"{provider.Key}|{limitId}|{latest.WindowDurationMins:0}" : legacySeries;
                foreach (var (kind, alert) in Warnings(provider, window, now, NamesGroup(provider, latest)))
                {
                    // A warning a version without model groups already sent for this window and reset is not sent again.
                    // Only the group's own key is recorded, so groups sharing a reset never hold back each other's warnings.
                    if (series != legacySeries && state.Sent.ContainsKey($"{legacySeries}-{reset}-{kind}")) { continue; }
                    if (state.Sent.TryAdd($"{series}-{reset}-{kind}", latest.ResetAt)) { alerts.Add(alert); }
                }
            }
        }

        // A key names its window's reset, so once that has passed by a day it cannot come round again.
        foreach (var (key, reset) in state.Sent.ToList()) { if (now - reset > TimeSpan.FromDays(1)) { state.Sent.Remove(key); } }
        if (JsonSerializer.Serialize(state) != before) { Save(state); }
        return alerts;
    }

    /// <summary>A one-quota provider keeps the key earlier versions saved; a model group adds its id.</summary>
    private static string ReminderId(string provider, Snapshot latest) => latest.LimitId is { Length: > 0 } limitId
        ? $"{provider}|{limitId}|{latest.WindowDurationMins:0}-reset"
        : $"{provider}-{latest.WindowDurationMins:0}-reset";

    /// <summary>"codex-300-reset" or "gemini|antigravity:gemini-models|300-reset"; null for anything else.</summary>
    private static (string Provider, string? LimitId, double Minutes)? ParseReminder(string id)
    {
        if (!id.EndsWith("-reset", StringComparison.Ordinal)) { return null; }
        var body = id[..^"-reset".Length];
        var first = body.IndexOf('|');
        var (provider, limitId, minutes) = first switch
        {
            > 0 when body.LastIndexOf('|') is var last && last > first => (body[..first], (string?)body[(first + 1)..last], body[(last + 1)..]),
            < 0 when body.LastIndexOf('-') is > 0 and var dash => (body[..dash], (string?)null, body[(dash + 1)..]),
            _ => ("", (string?)null, ""),
        };
        return provider.Length > 0 && limitId is not "" && double.TryParse(minutes, NumberStyles.Float, CultureInfo.InvariantCulture, out var value)
            ? (provider, limitId, value) : null;
    }

    /// <summary>The Mac's evaluate(warnings:): only for a fresh, confident reading of a window that has not reset.</summary>
    /// <param name="includeGroupName">Names the Antigravity model group, when several are shown or it is the partner models.</param>
    internal static IEnumerable<(string Kind, Alert Alert)> Warnings(ProviderInfo provider, QuotaWindow window, DateTimeOffset now, bool includeGroupName = false)
    {
        var (latest, forecast) = window;
        var age = now - latest.Timestamp;
        if (latest.LowConfidence || age < TimeSpan.Zero || age > TimeSpan.FromHours(1) || forecast.Status == PaceStatus.NoData || latest.ResetAt <= now) { yield break; }
        var name = includeGroupName && latest.LimitName is { Length: > 0 }
            ? $"{provider.DashboardName} ({AntigravityGroup.ShortName(latest.LimitName, latest.LimitId)})" : provider.DashboardName;
        var label = latest.WindowLabel;
        var isLong = latest.WindowDurationMins >= 1_440;
        if (!isLong && latest.UsedPercent >= SessionUsageAbove)
        {
            yield return ("usage", new($"{name} {label} usage high", $"{label} usage is above {SessionUsageAbove:0}% (now {latest.UsedPercent:0}%)."));
        }
        if (forecast.Status == PaceStatus.Limited) { yield break; }
        if (!isLong && forecast.ProjectedUsed is { } session && session >= SessionForecastAbove)
        {
            yield return ("forecast", new($"{name} burn rate high", $"At your current pace, projected {session:0}% at reset."));
        }
        if (isLong && forecast.ProjectedUsed is { } end && end >= LongProjectedAbove)
        {
            yield return ("projected", new($"{name} {label} pace warning", $"Projected finish {end:0}%."));
        }
        if (Forecast.RunOutAt(window) is { } runOut && runOut > now
            && (isLong ? latest.ResetAt - runOut > LongRunOutMargin : runOut - now < SessionRunOutLead))
        {
            yield return ("runout", new($"{name} {label} limit forecast",
                $"Estimated run-out: {DashboardWindow.Clock(runOut)}, {Forecast.Span(latest.ResetAt - runOut)} before reset."));
        }
        if (isLong)
        {
            // The Mac's PaceCalculator: points above an even spread of the window.
            var start = latest.ResetAt.AddMinutes(-latest.WindowDurationMins);
            var elapsed = Math.Clamp((now - start).TotalMinutes / latest.WindowDurationMins, 0, 1);
            var ahead = latest.UsedPercent - elapsed * 100;
            if (ahead >= LongPaceAbovePoints) { yield return ("pace", new($"{name} above {label} pace", $"You are +{ahead:0}pp above ideal pace.")); }
        }
    }

    private static string ResetName(double minutes) => minutes < 1_440 ? "5-hour" : minutes >= 28 * 1_440 ? "monthly" : "weekly";

    /// <summary>Several at once share one notification, since a new one replaces the last on the tray icon.</summary>
    internal static Alert? Combine(IReadOnlyList<Alert> alerts) => alerts.Count switch
    {
        0 => null,
        1 => alerts[0],
        _ => new($"ReserveGauge: {alerts.Count} alerts", Trim(string.Join(Environment.NewLine, alerts.Select(a => a.Title)))),
    };

    /// <summary>Windows cuts notification text at 255 characters.</summary>
    private static string Trim(string text) => text.Length <= 255 ? text : text[..254] + "…";

    private State Load()
    {
        try
        {
            if (File.Exists(path) && JsonSerializer.Deserialize<State>(File.ReadAllText(path)) is { Sent: not null, Reminders: not null } saved)
            {
                saved.Labels ??= [];
                return saved;
            }
        }
        catch (Exception exception) when (exception is JsonException or IOException or UnauthorizedAccessException) { }
        return new State();
    }

    private void Save(State state)
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            File.WriteAllText(path + ".tmp", JsonSerializer.Serialize(state));
            File.Move(path + ".tmp", path, overwrite: true);
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { }
    }
}
