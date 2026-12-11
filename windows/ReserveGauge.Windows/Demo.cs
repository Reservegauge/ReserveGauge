namespace ReserveGauge.Windows;

/// <summary>Demo mode's example data, as the Mac's DemoProvider: quota windows with enough history for the forecast,
/// what-ifs and recommendations, a week of usage and some agent activity. Generated in memory; nothing is written.</summary>
internal static class Demo
{
    internal static IReadOnlyList<Snapshot> Snapshots(DateTimeOffset now) =>
    [
        .. Session("codex", now, used: 22, resetInMinutes: 200), .. Long("codex", now, used: 34, days: 7, elapsedDays: 3.2),
        .. Session("claude", now, used: 28, resetInMinutes: 168), .. Long("claude", now, used: 41, days: 7, elapsedDays: 3.4),
        .. Long("grok", now, used: 11, days: 30, elapsedDays: 6),
        // Antigravity's two model groups, as its CLI reports them. Claude and GPT shows once partner models are switched on.
        // Gemini Models has least left in both windows, so the taskbar (which watches every group) shows the same group as
        // the card. Both stay on pace, so the forecast opens on Claude. Each week opened over three days ago, with readings
        // far enough apart that both forecast from their usual pattern.
        .. Session("gemini", now, used: 17, resetInMinutes: 230, Gemini, "Gemini Models"), .. Long("gemini", now, used: 27, days: 7, elapsedDays: 3.1, Gemini, "Gemini Models"),
        .. Session("gemini", now, used: 12, resetInMinutes: 185, AntigravityGroup.PartnerId, AntigravityGroup.PartnerName),
        .. Long("gemini", now, used: 21, days: 7, elapsedDays: 3.2, AntigravityGroup.PartnerId, AntigravityGroup.PartnerName),
    ];

    private const string Gemini = "antigravity:gemini-models";

    /// <summary>The Mac's demo agents, as the owner asked: Codex running two, Claude Code one, Gemini just finished.</summary>
    internal static AgentActivity.Reading Agent(string provider) => provider switch
    {
        "codex" => new(AgentState.Working, 2),
        "claude" => new(AgentState.Working, 1),
        "gemini" => new(AgentState.Finished, 0),
        _ => new(AgentState.Idle, 0),
    };

    /// <summary>The Mac's demo daily series (a few million tokens a day) and spend (US$ 11 and 23 a week, 4 today, 146 over 30 days).</summary>
    internal static UsageSummary Usage(DateTimeOffset now)
    {
        var today = DateOnly.FromDateTime(now.ToLocalTime().Date);
        var days = Enumerable.Range(0, 7).Select(i => today.AddDays(i - 6)).ToArray();
        ProviderUsage Usage(int[] millions, double weekUsd, long[] weeks)
        {
            var tokens = millions.Select(m => m * 1_000_000L).ToArray();
            return new(tokens, days, (long)tokens.Average(), weekUsd * UsageLog.GbpPerUsd, weeks, true);
        }
        return new(new Dictionary<string, ProviderUsage>
        {
            ["codex"] = Usage([9, 6, 14, 7, 12, 8, 5], 11, [52_000_000, 58_000_000, 49_000_000, 61_000_000]),
            ["claude"] = Usage([12, 15, 9, 18, 11, 14, 10], 23, [71_000_000, 80_000_000, 92_000_000, 89_000_000]),
        }, 4 * UsageLog.GbpPerUsd, 146 * UsageLog.GbpPerUsd, "14:00–18:00");
    }

    /// <summary>A five-hour window: 13 readings over the last two hours, easing up to the current figure.</summary>
    private static IEnumerable<Snapshot> Session(string provider, DateTimeOffset now, double used, double resetInMinutes, string? limitId = null, string? limitName = null)
    {
        var reset = now.AddMinutes(resetInMinutes);
        var span = Math.Min(300 - resetInMinutes, 120);
        for (var i = 0; i < 13; i++)
        {
            var share = i / 12.0;
            var value = Math.Round(used * Math.Pow(share, 0.78), 1);
            yield return new(provider, now.AddMinutes(-span * (1 - share)), reset, value, 100 - value, 300, LimitId: limitId, LimitName: limitName);
        }
    }

    /// <summary>A weekly or monthly window: ten readings spread evenly since it opened, rising steadily.</summary>
    private static IEnumerable<Snapshot> Long(string provider, DateTimeOffset now, double used, int days, double elapsedDays, string? limitId = null, string? limitName = null)
    {
        var reset = now.AddDays(days - elapsedDays);
        for (var i = 0; i < 10; i++)
        {
            var share = i / 9.0;
            var value = Math.Round(used * share, 1);
            yield return new(provider, now.AddDays(-elapsedDays * (1 - share)), reset, value, 100 - value, days * 1_440.0, LimitId: limitId, LimitName: limitName);
        }
    }
}
