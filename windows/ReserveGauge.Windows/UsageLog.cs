using System.Globalization;
using System.IO;
using System.Text.Json;

namespace ReserveGauge.Windows;

/// <summary>One logged model turn: counts and estimated API-equivalent cost only, never content.</summary>
internal sealed record UsageEvent(string Provider, DateTimeOffset At, long Tokens, double CostUsd);

/// <param name="Last7DaysTokens">Oldest first; index 6 is today, in local days.</param>
/// <param name="AverageDailyTokens">Mean over the active days of the last seven, so a day off does not halve it.</param>
/// <param name="WeekCostGbp">The last 7 × 24 hours, not calendar days, as the Mac's weekly spend.</param>
/// <param name="Weeks">Four rolling seven-day sums over the last 28 local days, oldest first.</param>
internal sealed record ProviderUsage(long[] Last7DaysTokens, DateOnly[] Last7Days, long AverageDailyTokens, double WeekCostGbp, long[] Weeks, bool HasHistory);

/// <param name="PeakWindow">Busiest four local hours over all scanned history, "HH:00–HH:00", or null with no tokens.</param>
internal sealed record UsageSummary(IReadOnlyDictionary<string, ProviderUsage> Providers, double TodayCostGbp, double Last30DaysCostGbp, string? PeakWindow);

/// <summary>Local token history from Claude Code transcripts and Codex rollouts, ported from the Mac's UsageHistory.
/// Agents append to these files while we read them, so each file is cached by the byte offset already parsed and a
/// refresh reads only the appended complete lines. Read is serialised by a lock; call it from one background task.</summary>
internal sealed class UsageLog
{
    /// <summary>The Mac's fixed conversion; spend is an estimate either way.</summary>
    internal const double GbpPerUsd = 0.79;
    private const int LookbackDays = 31;

    private readonly string _claudeRoot;
    private readonly string _codexHome;
    private readonly TimeZoneInfo _zone;
    private readonly string? _cachePath;
    private readonly Dictionary<string, FileState> _files = new(StringComparer.OrdinalIgnoreCase);
    private readonly Lock _gate = new();
    private bool _loaded;

    /// <param name="zone">Local days and hours; tests pin it so day boundaries do not depend on the machine.</param>
    /// <param name="cachePath">Where parsed turns persist between launches, as the Mac's history cache; null keeps them in memory.</param>
    internal UsageLog(string claudeRoot, string codexHome, TimeZoneInfo? zone = null, string? cachePath = null)
    {
        _claudeRoot = claudeRoot;
        _codexHome = codexHome;
        _zone = zone ?? TimeZoneInfo.Local;
        _cachePath = cachePath;
    }

    internal static UsageLog Default()
    {
        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        var codex = Environment.GetEnvironmentVariable("CODEX_HOME") is { Length: > 0 } custom ? custom : Path.Combine(home, ".codex");
        var cache = AppData.File("usage-cache.bin");
        return new UsageLog(Path.Combine(home, ".claude", "projects"), codex, cachePath: cache);
    }

    /// <summary>Rescans the logs and summarises them. Unreadable files and malformed lines count as nothing.</summary>
    internal UsageSummary Read(DateTimeOffset now)
    {
        lock (_gate)
        {
            if (!_loaded) { _loaded = true; Load(); }
            if (Scan(now)) { Save(); }
            return Summarise(Events(), now);
        }
    }

    // ---- Persistence: counts, times, model names and message ids only, never transcript content.

    private const int CacheVersion = 1;

    /// <summary>A missing, older-format or damaged cache is ignored and the next scan reads everything again.</summary>
    private void Load()
    {
        if (_cachePath is null || !File.Exists(_cachePath)) { return; }
        var loaded = new Dictionary<string, FileState>(StringComparer.OrdinalIgnoreCase);
        try
        {
            using var reader = new BinaryReader(File.OpenRead(_cachePath));
            if (reader.ReadInt32() != CacheVersion) { return; }
            for (var files = reader.ReadInt32(); files > 0; files--)
            {
                var path = reader.ReadString();
                var state = new FileState(reader.ReadBoolean()) { Offset = reader.ReadInt64(), Created = reader.ReadInt64() };
                for (var n = reader.ReadInt32(); n > 0; n--) { state.Identified[reader.ReadString()] = ReadTurn(reader); }
                for (var n = reader.ReadInt32(); n > 0; n--) { state.Anonymous.Add(ReadTurn(reader)); }
                for (var n = reader.ReadInt32(); n > 0; n--)
                {
                    state.Codex.Add(new UsageEvent("codex", new DateTimeOffset(reader.ReadInt64(), TimeSpan.Zero), reader.ReadInt64(), reader.ReadDouble()));
                }
                loaded[path] = state;
            }
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or EndOfStreamException or ArgumentException or FormatException) { return; }
        foreach (var (path, state) in loaded) { _files[path] = state; }

        static ClaudeTurn ReadTurn(BinaryReader reader) => new(new DateTimeOffset(reader.ReadInt64(), TimeSpan.Zero), reader.ReadInt64(),
            reader.ReadInt64(), reader.ReadInt64(), reader.ReadInt64(), reader.ReadBoolean() ? reader.ReadString() : null);
    }

    /// <summary>Written beside the target and swapped in, so a crash mid-write leaves the previous cache whole.</summary>
    private void Save()
    {
        if (_cachePath is null) { return; }
        var temporary = _cachePath + ".tmp";
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(_cachePath)!);
            using (var writer = new BinaryWriter(File.Create(temporary)))
            {
                writer.Write(CacheVersion);
                writer.Write(_files.Count);
                foreach (var (path, state) in _files)
                {
                    writer.Write(path); writer.Write(state.Claude); writer.Write(state.Offset); writer.Write(state.Created);
                    writer.Write(state.Identified.Count);
                    foreach (var (id, turn) in state.Identified) { writer.Write(id); WriteTurn(writer, turn); }
                    writer.Write(state.Anonymous.Count);
                    foreach (var turn in state.Anonymous) { WriteTurn(writer, turn); }
                    writer.Write(state.Codex.Count);
                    foreach (var e in state.Codex) { writer.Write(e.At.UtcTicks); writer.Write(e.Tokens); writer.Write(e.CostUsd); }
                }
            }
            File.Move(temporary, _cachePath, overwrite: true);
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { try { File.Delete(temporary); } catch (IOException) { } }

        static void WriteTurn(BinaryWriter writer, ClaudeTurn turn)
        {
            writer.Write(turn.At.UtcTicks); writer.Write(turn.Input); writer.Write(turn.Output); writer.Write(turn.CacheRead); writer.Write(turn.CacheWrite);
            writer.Write(turn.Model is not null);
            if (turn.Model is not null) { writer.Write(turn.Model); }
        }
    }

    // ---- Scanning

    private sealed class FileState(bool claude)
    {
        internal readonly bool Claude = claude;
        internal long Offset;
        /// <summary>Creation time in ticks: a log deleted and written again at the same path is a different file.</summary>
        internal long Created;
        internal readonly Dictionary<string, ClaudeTurn> Identified = [];
        internal readonly List<ClaudeTurn> Anonymous = [];
        internal readonly List<UsageEvent> Codex = [];
    }

    /// <summary>Claude's cost-tracking contract repeats an assistant message across streamed blocks and resumed
    /// transcripts, so turns are kept with their split to be merged by message id before costing.</summary>
    private readonly record struct ClaudeTurn(DateTimeOffset At, long Input, long Output, long CacheRead, long CacheWrite, string? Model)
    {
        internal long Tokens => Input + Output + CacheRead + CacheWrite;
        internal double CostUsd => Pricing.Cost(Pricing.Claude(Model), Input, Output, CacheRead, CacheWrite);
        internal ClaudeTurn Merge(ClaudeTurn other) => new(At < other.At ? At : other.At, Math.Max(Input, other.Input),
            Math.Max(Output, other.Output), Math.Max(CacheRead, other.CacheRead), Math.Max(CacheWrite, other.CacheWrite), Model ?? other.Model);
    }

    /// <summary>True when anything was read or dropped, so the cache needs saving.</summary>
    private bool Scan(DateTimeOffset now)
    {
        var changed = false;
        var cutoff = now.UtcDateTime.AddDays(-LookbackDays);
        var live = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var (file, claude) in Files(_claudeRoot, true)
            .Concat(Files(Path.Combine(_codexHome, "sessions"), false))
            .Concat(Files(Path.Combine(_codexHome, "archived_sessions"), false)))
        {
            try
            {
                file.Refresh();
                if (!file.Exists || file.LastWriteTimeUtc < cutoff) { continue; }
                live.Add(file.FullName);
                var length = file.Length;
                var created = file.CreationTimeUtc.Ticks;
                // Logs only grow; a shorter or recreated file was rewritten, so its cached turns are stale.
                if (!_files.TryGetValue(file.FullName, out var state) || length < state.Offset || state.Created != created)
                {
                    state = new FileState(claude) { Created = created };
                    _files[file.FullName] = state;
                    changed = true;
                }
                if (length > state.Offset)
                {
                    var offset = Parse(file.FullName, state);
                    changed |= offset != state.Offset;
                    state.Offset = offset;
                }
            }
            catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { }
        }
        foreach (var gone in _files.Keys.Where(path => !live.Contains(path)).ToList()) { _files.Remove(gone); changed = true; }
        return changed;
    }

    private static IEnumerable<(FileInfo, bool)> Files(string root, bool claude)
    {
        List<FileInfo> found;
        try
        {
            if (!Directory.Exists(root)) { return []; }
            var options = new EnumerationOptions { RecurseSubdirectories = true, IgnoreInaccessible = true };
            found = new DirectoryInfo(root).EnumerateFiles("*.jsonl", options).ToList();
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { return []; }
        return found.Select(file => (file, claude));
    }

    /// <summary>Parses complete lines from the cached offset to the end and returns the offset after the last newline,
    /// leaving a partly written line for the next scan. Reads in chunks so a large transcript is never held whole.</summary>
    private static long Parse(string path, FileState state)
    {
        using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1, FileOptions.SequentialScan);
        stream.Seek(state.Offset, SeekOrigin.Begin);
        var offset = state.Offset;
        var buffer = new byte[1 << 20];
        var filled = 0;
        while (true)
        {
            if (filled == buffer.Length) { Array.Resize(ref buffer, buffer.Length * 2); }
            var read = stream.Read(buffer, filled, buffer.Length - filled);
            if (read == 0) { return offset; }
            var scanFrom = filled;
            filled += read;
            var lineStart = 0;
            int newline;
            while ((newline = buffer.AsSpan(scanFrom, filled - scanFrom).IndexOf((byte)'\n')) >= 0)
            {
                var end = scanFrom + newline;
                Line(buffer.AsMemory(lineStart, end - lineStart), state);
                lineStart = scanFrom = end + 1;
            }
            offset += lineStart;
            Buffer.BlockCopy(buffer, lineStart, buffer, 0, filled - lineStart);
            filled -= lineStart;
        }
    }

    private static void Line(ReadOnlyMemory<byte> line, FileState state)
    {
        // Most transcript lines are tool output with no usage; skipping them unparsed keeps a cold scan quick.
        if (line.Span.IndexOf(state.Claude ? "\"usage\""u8 : "\"token_count\""u8) < 0) { return; }
        try
        {
            using var document = JsonDocument.Parse(line);
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object) { return; }
            if (state.Claude) { ClaudeLine(root, state); } else { CodexLine(root, state); }
        }
        catch (JsonException) { }
    }

    private static void ClaudeLine(JsonElement root, FileState state)
    {
        if (Timestamp(root) is not { } at) { return; }
        var message = root.TryGetProperty("message", out var m) && m.ValueKind == JsonValueKind.Object ? m : (JsonElement?)null;
        JsonElement usage;
        if (!(message is { } msg && msg.TryGetProperty("usage", out usage) && usage.ValueKind == JsonValueKind.Object)
            && !(root.TryGetProperty("usage", out usage) && usage.ValueKind == JsonValueKind.Object)) { return; }
        var turn = new ClaudeTurn(at, Count(usage, "input_tokens"), Count(usage, "output_tokens"),
            Count(usage, "cache_read_input_tokens"), Count(usage, "cache_creation_input_tokens"),
            Text(message, "model") ?? Text(root, "model"));
        if (turn.Tokens <= 0) { return; }
        // Without an id there is no safe deduplication, so the turn counts as logged, as on the Mac.
        if (Text(message, "id") is { Length: > 0 } id)
        {
            state.Identified[id] = state.Identified.TryGetValue(id, out var seen) ? seen.Merge(turn) : turn;
        }
        else { state.Anonymous.Add(turn); }
    }

    private static void CodexLine(JsonElement root, FileState state)
    {
        if (Text(root, "timestamp") is not { Length: >= 10 } || Timestamp(root) is not { } at) { return; }
        if (!root.TryGetProperty("payload", out var payload) || payload.ValueKind != JsonValueKind.Object
            || Text(payload, "type") != "token_count"
            || !payload.TryGetProperty("info", out var info) || info.ValueKind != JsonValueKind.Object
            || !info.TryGetProperty("last_token_usage", out var last) || last.ValueKind != JsonValueKind.Object) { return; }
        var tokens = Count(last, "total_tokens", clamp: false);
        if (tokens <= 0) { return; }
        var cached = Count(last, "cached_input_tokens", clamp: false);
        var fresh = Math.Max(0, Count(last, "input_tokens", clamp: false) - cached);
        // Codex copies the Responses output_tokens; reasoning tokens are a subset, not extra.
        var cost = Pricing.Cost(Pricing.Codex, fresh, Count(last, "output_tokens", clamp: false), cached, 0);
        state.Codex.Add(new UsageEvent("codex", at, tokens, cost));
    }

    private static string? Text(JsonElement? element, string name) =>
        element is { ValueKind: JsonValueKind.Object } e && e.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;

    /// <summary>The Mac reads counts as integers or truncated doubles and treats anything else as zero.</summary>
    private static long Count(JsonElement element, string name, bool clamp = true)
    {
        if (!element.TryGetProperty(name, out var value) || value.ValueKind != JsonValueKind.Number) { return 0; }
        var count = value.TryGetInt64(out var whole) ? whole : (long)value.GetDouble();
        return clamp ? Math.Max(0, count) : count;
    }

    /// <summary>ISO 8601 as both tools write it, or epoch seconds or milliseconds as the Mac also accepts.</summary>
    private static DateTimeOffset? Timestamp(JsonElement root)
    {
        if (Text(root, "timestamp") is not { } raw) { return null; }
        if (DateTimeOffset.TryParse(raw, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var parsed)) { return parsed; }
        if (double.TryParse(raw, NumberStyles.Float, CultureInfo.InvariantCulture, out var epoch) && double.IsFinite(epoch))
        {
            try { return DateTimeOffset.FromUnixTimeMilliseconds((long)(epoch > 5_000_000_000 ? epoch : epoch * 1000)); }
            catch (ArgumentOutOfRangeException) { return null; }
        }
        return null;
    }

    /// <summary>Resumed and forked transcripts repeat messages in another file, so identified turns are merged across
    /// every file before they count once.</summary>
    private List<UsageEvent> Events()
    {
        var events = new List<UsageEvent>();
        var merged = new Dictionary<string, ClaudeTurn>();
        foreach (var state in _files.Values)
        {
            events.AddRange(state.Codex);
            events.AddRange(state.Anonymous.Select(Claude));
            foreach (var (id, turn) in state.Identified) { merged[id] = merged.TryGetValue(id, out var seen) ? seen.Merge(turn) : turn; }
        }
        events.AddRange(merged.Values.Select(Claude));
        return events;
        static UsageEvent Claude(ClaudeTurn turn) => new("claude", turn.At, turn.Tokens, turn.CostUsd);
    }

    // ---- Summary

    private UsageSummary Summarise(IReadOnlyList<UsageEvent> events, DateTimeOffset now)
    {
        var today = Day(now);
        var providers = new Dictionary<string, ProviderUsage>();
        foreach (var provider in new[] { "claude", "codex" })
        {
            var byDay = new Dictionary<DateOnly, long>();
            var weekCost = 0.0;
            foreach (var e in events.Where(e => e.Provider == provider))
            {
                var day = Day(e.At);
                byDay[day] = byDay.GetValueOrDefault(day) + e.Tokens;
                if (e.At >= now.AddDays(-7)) { weekCost += e.CostUsd; }
            }
            var days = Enumerable.Range(0, 28).Select(i => today.AddDays(i - 27)).ToArray();
            var tokens = days.Select(day => byDay.GetValueOrDefault(day)).ToArray();
            var last7 = tokens[21..];
            var active = last7.Where(t => t > 0).ToArray();
            providers[provider] = new ProviderUsage(last7, days[21..],
                active.Length == 0 ? 0 : (long)Math.Round(active.Average()), weekCost * GbpPerUsd,
                Enumerable.Range(0, 4).Select(week => tokens.Skip(week * 7).Take(7).Sum()).ToArray(), active.Length > 0);
        }
        var hours = new long[24];
        foreach (var e in events) { hours[TimeZoneInfo.ConvertTime(e.At, _zone).Hour] += e.Tokens; }
        return new UsageSummary(providers,
            events.Where(e => Day(e.At) == today).Sum(e => e.CostUsd) * GbpPerUsd,
            events.Where(e => e.At >= now.AddDays(-30)).Sum(e => e.CostUsd) * GbpPerUsd,
            Peak(hours));
    }

    private DateOnly Day(DateTimeOffset at) => DateOnly.FromDateTime(TimeZoneInfo.ConvertTime(at, _zone).DateTime);

    /// <summary>The Mac slides a four-hour block from 00:00 to 20:00 without wrapping past midnight; the earliest busiest
    /// block wins a tie.</summary>
    private static string? Peak(long[] hours)
    {
        if (hours.Sum() <= 0) { return null; }
        var (best, bestSum) = (0, -1L);
        for (var start = 0; start <= 20; start++)
        {
            var sum = hours[start] + hours[start + 1] + hours[start + 2] + hours[start + 3];
            if (sum > bestSum) { (best, bestSum) = (start, sum); }
        }
        return $"{best:00}:00–{(best + 4) % 24:00}:00";
    }

    // ---- Formatting, as the Mac's NumberFormatting

    /// <summary>Compact count: 1.2B, 63M, 4K. Midpoints round to even, as the Mac's printf does.</summary>
    internal static string Tokens(long n)
    {
        double v = n;
        if (v >= 1e9) { return Math.Round(v / 1e9, 1, MidpointRounding.ToEven).ToString("0.0", CultureInfo.InvariantCulture) + "B"; }
        if (v >= 1e6) { return Math.Round(v / 1e6, MidpointRounding.ToEven).ToString("0", CultureInfo.InvariantCulture) + "M"; }
        if (v >= 1e3) { return Math.Round(v / 1e3, MidpointRounding.ToEven).ToString("0", CultureInfo.InvariantCulture) + "K"; }
        return n.ToString(CultureInfo.InvariantCulture);
    }

    /// <summary>Pounds already converted, or with <paramref name="pounds"/> off the US dollars they came from, as the Mac's
    /// money(gbp:): whole and grouped from 100, two decimals below.</summary>
    internal static string Money(double gbp, bool pounds = true)
    {
        var value = pounds ? gbp : gbp / GbpPerUsd;
        return (pounds ? "£" : "$") + (value >= 100
            ? Math.Round(value, MidpointRounding.ToEven).ToString("#,0", CultureInfo.InvariantCulture)
            : value.ToString("0.00", CultureInfo.InvariantCulture));
    }

    /// <summary>Week-over-week change in whole percent, or null ("new") when last week is too thin to be a baseline:
    /// a near-empty prior week would read as a meaningless +14000%.</summary>
    internal static int? TrendPercent(long thisWeek, long lastWeek) =>
        lastWeek >= 100_000 && lastWeek >= thisWeek * 0.05
            ? (int)Math.Round((thisWeek - lastWeek) / (double)lastWeek * 100, MidpointRounding.AwayFromZero)
            : null;

    /// <summary>Approximate USD per million tokens, verbatim from the Mac. Rough by design and labelled as estimates;
    /// cache reads matter because most logged tokens are cache reads.</summary>
    private static class Pricing
    {
        internal readonly record struct Rate(double Input, double Output, double CacheRead, double CacheWrite);

        internal static Rate Claude(string? model)
        {
            var m = (model ?? "").ToLowerInvariant();
            if (m.Contains("fable", StringComparison.Ordinal)) { return new(10, 50, 1.0, 12.5); }
            if (m.Contains("opus", StringComparison.Ordinal)) { return new(15, 75, 1.5, 18.75); }
            if (m.Contains("haiku", StringComparison.Ordinal)) { return new(0.8, 4, 0.08, 1.0); }
            return new(3, 15, 0.3, 3.75);
        }

        /// <summary>GPT-5 class pricing for Codex.</summary>
        internal static readonly Rate Codex = new(1.25, 10, 0.125, 0);

        internal static double Cost(Rate rate, long input, long output, long cacheRead, long cacheWrite) =>
            (input * rate.Input + output * rate.Output + cacheRead * rate.CacheRead + cacheWrite * rate.CacheWrite) / 1_000_000;
    }
}
