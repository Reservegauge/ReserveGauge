using System.Collections.Concurrent;
using System.IO;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media.Animation;
using Media = System.Windows.Media;
using Orientation = System.Windows.Controls.Orientation;
using Point = System.Windows.Point;

namespace ReserveGauge.Windows;

internal enum AgentState { Idle, Working, Finished }

/// <summary>Counts running Claude Code and Codex agents the way the Mac's ActivityMonitor does: each agent streams
/// its session transcript, so a transcript written in the last minute is one agent at work.</summary>
internal static class AgentScan
{
    internal static readonly TimeSpan Window = TimeSpan.FromSeconds(60);

    internal static string ClaudeRoot => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".claude", "projects");

    internal static string CodexRoot => Path.Combine(
        Environment.GetEnvironmentVariable("CODEX_HOME") is { Length: > 0 } home ? home : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".codex"),
        "sessions");

    /// <summary>Gemini agents run in Antigravity: its own CLI keeps conversations under ~/.gemini, and T3 Code runs
    /// it with a data folder of its own.</summary>
    internal static string[] GeminiRoots
    {
        get
        {
            var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            return [Path.Combine(home, ".gemini"), Path.Combine(home, ".t3", "userdata", "providers", "antigravity")];
        }
    }

    /// <summary>Antigravity logs each conversation's steps to brain/&lt;id&gt;/.system_generated/logs/transcript.jsonl.</summary>
    internal const string GeminiTranscript = "transcript.jsonl";

    /// <summary>Transcripts touched within the window. Codex keeps old sessions in dated folders and resumes into them,
    /// so the whole tree is read; only Codex's rollout files count there. Unreadable folders count as nothing.</summary>
    internal static int Active(string root, string prefix, DateTime nowUtc) => Recent(root, prefix + "*.jsonl", nowUtc).Count;

    /// <summary>Each transcript matching the pattern touched within the window (or <paramref name="within"/>), with when.</summary>
    internal static List<(string Path, DateTime WrittenUtc)> Recent(string root, string pattern, DateTime nowUtc, TimeSpan? within = null)
    {
        try
        {
            if (!Directory.Exists(root)) { return []; }
            var options = new EnumerationOptions { RecurseSubdirectories = true, IgnoreInaccessible = true };
            return new DirectoryInfo(root).EnumerateFiles(pattern, options)
                .Where(file => nowUtc - file.LastWriteTimeUtc < (within ?? Window))
                .Select(file => (file.FullName, file.LastWriteTimeUtc))
                .ToList();
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { return []; }
    }

    /// <summary>Whether an Antigravity conversation is part-way through a turn. A turn ends with the model's reply
    /// that calls no tools; any other last step (the prompt, a tool call, its output, a step still running) means the
    /// model is thinking or a tool is running, which can be quiet for minutes. A last line still being written counts
    /// as mid-turn. Only the end of the file is read.</summary>
    internal static bool GeminiMidTurn(string transcript)
    {
        try
        {
            using var file = new FileStream(transcript, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            var length = (int)Math.Min(file.Length, 256 * 1024);
            file.Seek(-length, SeekOrigin.End);
            var buffer = new byte[length];
            file.ReadExactly(buffer);
            var lines = System.Text.Encoding.UTF8.GetString(buffer).Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
            // The first line may be cut off by the window.
            if (lines.Length <= (file.Length > length ? 1 : 0)) { return false; }
            try
            {
                using var document = JsonDocument.Parse(lines[^1]);
                var step = document.RootElement;
                if (step.ValueKind != JsonValueKind.Object) { return false; }
                var finished = step.TryGetProperty("type", out var type) && type.ValueKind == JsonValueKind.String && type.GetString() == "PLANNER_RESPONSE"
                    && step.TryGetProperty("status", out var status) && status.ValueKind == JsonValueKind.String && status.GetString() == "DONE"
                    && !(step.TryGetProperty("tool_calls", out var tools) && (tools.ValueKind == JsonValueKind.Object || tools.ValueKind == JsonValueKind.Array && tools.GetArrayLength() > 0));
                return !finished;
            }
            catch (JsonException) { return true; }
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or ArgumentException) { return false; }
    }

    /// <summary>Working while any agent runs; afterwards finished, until the next run. Idle only before any run was seen.</summary>
    internal static AgentState Next(AgentState previous, int active) =>
        active > 0 ? AgentState.Working : previous == AgentState.Idle ? AgentState.Idle : AgentState.Finished;
}

/// <summary>One Claude Code session's latest hook record: working from a prompt until the turn stops, waiting on the
/// user, or done.</summary>
internal sealed record HookRecord(string State, DateTime AtUtc, string? Transcript);

/// <summary>Reads the records the activity hook writes (ClaudeHooks). They keep a turn counted as working through
/// long quiet tool calls, when nothing is written to its transcript.</summary>
internal static class HookSessions
{
    /// <summary>A working turn whose transcript has been silent this long is treated as over: a crash or a closed
    /// window sends no Stop. Long enough for a slow build or test run.</summary>
    internal static readonly TimeSpan Quiet = TimeSpan.FromMinutes(10);

    /// <summary>Older records are deleted: one lands per session and nothing else removes them.</summary>
    internal static readonly TimeSpan Retention = TimeSpan.FromDays(1);

    internal static HookRecord? Parse(string json)
    {
        try
        {
            using var document = JsonDocument.Parse(json);
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object
                || !root.TryGetProperty("state", out var state) || state.ValueKind != JsonValueKind.String
                || !root.TryGetProperty("ts", out var ts) || ts.ValueKind != JsonValueKind.Number) { return null; }
            var transcript = root.TryGetProperty("transcript", out var path) && path.ValueKind == JsonValueKind.String && path.GetString() is { Length: > 0 } text ? text : null;
            return new HookRecord(state.GetString()!, DateTime.UnixEpoch.AddSeconds(ts.GetDouble()), transcript);
        }
        catch (Exception exception) when (exception is JsonException or ArgumentOutOfRangeException) { return null; }
    }

    /// <summary>Whether the session's turn is still running. <paramref name="writtenAt"/> gives a transcript's last
    /// write, and <paramref name="interrupted"/> whether it ends with the user stopping the turn, which sends no Stop.</summary>
    internal static bool Working(HookRecord record, DateTime nowUtc, Func<string, DateTime?> writtenAt, Func<string, bool> interrupted)
    {
        var written = record.Transcript is { } transcript ? writtenAt(transcript) : null;
        var latest = written is { } w && w > record.AtUtc ? w : record.AtUtc;
        if (nowUtc - latest >= Quiet) { return false; }
        return record.State switch
        {
            "working" => record.Transcript is null || !interrupted(record.Transcript),
            // Waiting on a permission prompt is not work, until the transcript moves on after it.
            "waiting" => written is { } resumed && resumed > record.AtUtc.AddSeconds(1),
            _ => false,
        };
    }

    /// <summary>Whether the last conversation line of a transcript is Claude Code's note that the user interrupted the
    /// turn. Bookkeeping lines written after it are skipped. Only the last 64 KB are read.</summary>
    internal static bool Interrupted(string transcript)
    {
        try
        {
            using var file = new FileStream(transcript, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            var length = (int)Math.Min(file.Length, 64 * 1024);
            file.Seek(-length, SeekOrigin.End);
            var buffer = new byte[length];
            file.ReadExactly(buffer);
            var lines = System.Text.Encoding.UTF8.GetString(buffer).Split('\n', StringSplitOptions.RemoveEmptyEntries);
            // The first line may be cut off by the 64 KB window.
            for (var i = lines.Length - 1; i >= (file.Length > length ? 1 : 0); i--)
            {
                try
                {
                    using var document = JsonDocument.Parse(lines[i]);
                    var root = document.RootElement;
                    if (!root.TryGetProperty("type", out var type) || type.GetString() is not ("user" or "assistant") || root.TryGetProperty("isSidechain", out var side) && side.ValueKind == JsonValueKind.True) { continue; }
                    return type.GetString() == "user" && root.TryGetProperty("message", out var message) && message.TryGetProperty("content", out var content)
                        && content.ValueKind == JsonValueKind.Array && content.EnumerateArray().Any(part =>
                            part.ValueKind == JsonValueKind.Object && part.TryGetProperty("text", out var words) && words.ValueKind == JsonValueKind.String
                            && words.GetString()!.StartsWith("[Request interrupted by user", StringComparison.Ordinal));
                }
                catch (JsonException) { }
            }
            return false;
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or ArgumentException) { return false; }
    }
}

/// <summary>Whether Claude Code, Codex and Gemini (Antigravity) agents are working, for as long as the app runs, so the taskbar strip can
/// show it while the dashboard is closed. The dashboard's Agents card reads the same answers.
/// File notifications track transcript writes. A short poll reads child markers and T3 activity,
/// and a full scan once a minute catches writes that notifications missed.</summary>
internal static class AgentActivity
{
    internal sealed record Reading(AgentState State, int Count, int Subagents = 0)
    {
        internal string WorkingText
        {
            get
            {
                var running = Count > 1 ? $"{Count} running" : "Running";
                return Subagents switch
                {
                    0 => running,
                    1 => $"{running} · 1 subagent",
                    _ => $"{running} · {Subagents} subagents",
                };
            }
        }
    }

    /// <summary>One folder of transcripts. <paramref name="keep"/> is how long a write is remembered: a minute, or for
    /// Gemini as long as a quiet turn can still be running.</summary>
    private sealed class Source(string key, string root, string pattern, TimeSpan keep)
    {
        internal string Key { get; } = key;
        internal string Root { get; } = root;
        internal string Pattern { get; } = pattern;
        internal TimeSpan Keep { get; } = keep;
        internal FileSystemWatcher? Watcher { get; set; }
        /// <summary>When each recently written transcript was last written, from notifications and scans.</summary>
        internal ConcurrentDictionary<string, DateTime> Writes { get; } = new();
    }

    private static readonly Reading Idle = new(AgentState.Idle, 0);
    private static readonly Dictionary<string, Reading> current = [];
    private static Source[] sources = [];
    private static System.Windows.Threading.Dispatcher? dispatcher;
    private static System.Windows.Threading.DispatcherTimer? quiet;
    private static int pending;
    private static bool scanning;
    private static List<T3Agent> t3 = [];
    private static int claudeChildren, codexChildren;
    private static bool polling;
    private static List<T3Agent> shownT3 = [];
    private static readonly ConcurrentDictionary<string, HookRecord> hooks = new(StringComparer.OrdinalIgnoreCase);
    private static FileSystemWatcher? hookWatcher;
    private static readonly Dictionary<(string, DateTime), bool> interruptions = [];
    private static readonly Dictionary<(string, DateTime), bool> midTurns = [];

    /// <summary>Raised on the UI thread, and only when a provider's state or agent count changes.</summary>
    internal static event EventHandler? Changed;

    internal static bool Watches(string provider) => provider is "claude" or "codex" or "gemini";

    /// <summary>In demo mode, the demo's agents, so the strip and the Agents card both show them.</summary>
    internal static Reading For(string provider) => AppSettings.Current.DemoMode ? Demo.Agent(provider)
        : current.TryGetValue(provider, out var reading) ? reading : Idle;

    /// <summary>The provider's agents that T3 Code has running, with their models.</summary>
    internal static IEnumerable<T3Agent> Details(string provider) =>
        AppSettings.Current.DemoMode ? [] : t3.Where(agent => agent.Provider == provider);

    /// <summary>Begins watching on the calling (UI) thread. Called once at startup.</summary>
    internal static void Start()
    {
        if (dispatcher is not null) { return; }
        dispatcher = System.Windows.Threading.Dispatcher.CurrentDispatcher;
        sources = [
            new("claude", AgentScan.ClaudeRoot, "*.jsonl", AgentScan.Window),
            new("codex", AgentScan.CodexRoot, "rollout-*.jsonl", AgentScan.Window),
            .. AgentScan.GeminiRoots.Select(root => new Source("gemini", root, AgentScan.GeminiTranscript, HookSessions.Quiet)),
        ];
        quiet = new() { Interval = TimeSpan.FromSeconds(5) };
        quiet.Tick += (_, _) => Evaluate();
        var backstop = new System.Windows.Threading.DispatcherTimer { Interval = TimeSpan.FromMinutes(1) };
        backstop.Tick += async (_, _) => await ScanAsync();
        backstop.Start();
        var t3Poll = new System.Windows.Threading.DispatcherTimer { Interval = TimeSpan.FromSeconds(2) };
        t3Poll.Tick += async (_, _) => await PollActivity();
        t3Poll.Start();
        _ = PollActivity();
        _ = ScanAsync();
    }

    /// <summary>Starts notifications for a folder once it exists; an agent installed later is picked up by the scan.</summary>
    private static void Watch(Source source)
    {
        if (source.Watcher is not null || !Directory.Exists(source.Root)) { return; }
        try
        {
            var watcher = new FileSystemWatcher(source.Root, source.Pattern)
            {
                IncludeSubdirectories = true,
                NotifyFilter = NotifyFilters.LastWrite | NotifyFilters.Size | NotifyFilters.FileName,
                InternalBufferSize = 64 * 1024,
            };
            void Written(object sender, FileSystemEventArgs e)
            {
                source.Writes[e.FullPath] = DateTime.UtcNow;
                if (Interlocked.Exchange(ref pending, 1) == 0) { dispatcher!.BeginInvoke(Evaluate, System.Windows.Threading.DispatcherPriority.Background); }
            }
            watcher.Changed += Written;
            watcher.Created += Written;
            // Too many changes at once overflow the buffer: read the folders instead.
            watcher.Error += (_, _) => dispatcher!.BeginInvoke(async () => await ScanAsync());
            watcher.EnableRaisingEvents = true;
            source.Watcher = watcher;
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or ArgumentException) { }
    }

    private static async Task ScanAsync()
    {
        if (scanning) { return; }
        scanning = true;
        try
        {
            var now = DateTime.UtcNow;
            var found = await Task.Run(() => sources.Select(source => AgentScan.Recent(source.Root, source.Pattern, now, source.Keep)).ToList());
            var records = await Task.Run(LoadHooks);
            hooks.Clear();
            foreach (var (file, record) in records) { hooks[file] = record; }
            WatchHooks();
            for (var i = 0; i < sources.Length; i++)
            {
                Watch(sources[i]);
                foreach (var (path, written) in found[i])
                {
                    sources[i].Writes.AddOrUpdate(path, written, (_, seen) => seen > written ? seen : written);
                }
            }
            Evaluate();
        }
        finally { scanning = false; }
    }

    /// <summary>Sessions writing their transcript now, together with those whose hooks say a turn is still running.</summary>
    private static int ClaudeCount(Source source, DateTime now)
    {
        var active = new HashSet<string>(source.Writes.Keys.Select(Normal), StringComparer.OrdinalIgnoreCase);
        foreach (var (file, record) in hooks)
        {
            if (HookSessions.Working(record, now, Written, Interrupted)) { active.Add(record.Transcript is { } path ? Normal(path) : file); }
        }
        return active.Count;

        DateTime? Written(string path)
        {
            try { return File.Exists(path) ? File.GetLastWriteTimeUtc(path) : null; }
            catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or ArgumentException) { return null; }
        }

        // A transcript written in the last minute is busy, and reading its end each tick would be waste.
        bool Interrupted(string path)
        {
            if (Written(path) is not { } written || now - written < AgentScan.Window) { return false; }
            if (!interruptions.TryGetValue((path, written), out var stopped))
            {
                if (interruptions.Count > 256) { interruptions.Clear(); }
                interruptions[(path, written)] = stopped = HookSessions.Interrupted(path);
            }
            return stopped;
        }
    }

    /// <summary>Conversations writing now, together with quiet ones whose last step says the turn is still going.
    /// A transcript written in the last minute is busy, so only quieter ones are read, once per write.</summary>
    private static int GeminiCount(Source source, DateTime now) => source.Writes.Count(pair =>
    {
        if (now - pair.Value < AgentScan.Window) { return true; }
        if (!midTurns.TryGetValue((pair.Key, pair.Value), out var going))
        {
            if (midTurns.Count > 256) { midTurns.Clear(); }
            midTurns[(pair.Key, pair.Value)] = going = AgentScan.GeminiMidTurn(pair.Key);
        }
        return going;
    });

    private static string Normal(string path)
    {
        try { return Path.GetFullPath(path); }
        catch (Exception exception) when (exception is ArgumentException or NotSupportedException or PathTooLongException) { return path; }
    }

    /// <summary>Every hook record, deleting those past retention.</summary>
    private static List<(string File, HookRecord Record)> LoadHooks()
    {
        var found = new List<(string, HookRecord)>();
        try
        {
            if (!Directory.Exists(ClaudeHooks.RecordsFolder)) { return found; }
            foreach (var file in new DirectoryInfo(ClaudeHooks.RecordsFolder).EnumerateFiles("*.json"))
            {
                if (DateTime.UtcNow - file.LastWriteTimeUtc > HookSessions.Retention) { try { file.Delete(); } catch (IOException) { } continue; }
                if (ReadHook(file.FullName) is { } record) { found.Add((file.FullName, record)); }
            }
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { }
        return found;
    }

    private static HookRecord? ReadHook(string file)
    {
        try { return HookSessions.Parse(File.ReadAllText(file)); }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { return null; }
    }

    /// <summary>Hook records arrive as a file swapped into place, so renames count as writes.</summary>
    private static void WatchHooks()
    {
        if (hookWatcher is not null || !Directory.Exists(ClaudeHooks.RecordsFolder)) { return; }
        try
        {
            var watcher = new FileSystemWatcher(ClaudeHooks.RecordsFolder, "*.json") { NotifyFilter = NotifyFilters.LastWrite | NotifyFilters.FileName };
            void Seen(string path)
            {
                if (ReadHook(path) is { } record) { hooks[path] = record; } else { hooks.TryRemove(path, out _); }
                if (Interlocked.Exchange(ref pending, 1) == 0) { dispatcher!.BeginInvoke(Evaluate, System.Windows.Threading.DispatcherPriority.Background); }
            }
            watcher.Changed += (_, e) => Seen(e.FullPath);
            watcher.Created += (_, e) => Seen(e.FullPath);
            watcher.Renamed += (_, e) => Seen(e.FullPath);
            watcher.EnableRaisingEvents = true;
            hookWatcher = watcher;
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or ArgumentException) { }
    }

    /// <summary>Reads everything again now, as after the hooks are turned on.</summary>
    internal static void Rescan()
    {
        if (dispatcher is null) { return; }
        _ = ScanAsync();
        _ = PollActivity();
    }

    private static async Task PollActivity()
    {
        if (polling) { return; }
        polling = true;
        try
        {
            (t3, claudeChildren, codexChildren) = await Task.Run(() =>
            {
                var now = DateTime.UtcNow;
                var claude = CountSubagentMarkers(ClaudeHooks.SubagentsFolder("claude"), now);
                var codex = CountSubagentMarkers(ClaudeHooks.SubagentsFolder("codex"), now);
                return (T3Runs.Active(), claude > 0 && ClaudeHooks.SubagentsInstalled() ? claude : 0,
                    codex > 0 && ClaudeHooks.CodexInstalled() ? codex : 0);
            });
            Evaluate();
        }
        finally { polling = false; }
    }

    internal static int CountSubagentMarkers(string folder, DateTime now)
    {
        try
        {
            if (!Directory.Exists(folder)) { return 0; }
            var cutoff = now.AddHours(-1);
            return new DirectoryInfo(folder).EnumerateFiles("*.json")
                .Count(file => file.LastWriteTimeUtc >= cutoff && file.LastWriteTimeUtc <= now);
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { return 0; }
    }

    private static void Evaluate()
    {
        Volatile.Write(ref pending, 0);
        var now = DateTime.UtcNow;
        // A change of model or subagent redraws even when the count stays the same.
        var changed = !t3.SequenceEqual(shownT3);
        shownT3 = t3;
        var working = false;
        var counts = new Dictionary<string, int>();
        foreach (var source in sources)
        {
            foreach (var (path, written) in source.Writes)
            {
                if (now - written >= source.Keep) { source.Writes.TryRemove(new KeyValuePair<string, DateTime>(path, written)); }
            }
            var count = source.Key switch { "claude" => ClaudeCount(source, now), "gemini" => GeminiCount(source, now), _ => source.Writes.Count };
            counts[source.Key] = counts.GetValueOrDefault(source.Key) + count;
        }
        foreach (var (key, seen) in counts)
        {
            var standalone = key switch { "claude" => claudeChildren, "codex" => codexChildren, _ => 0 };
            var t3Agents = t3.Where(agent => agent.Provider == key).ToList();
            // Both T3 and standalone hooks may report the same child.
            var children = Math.Max(standalone, t3Agents.Count(agent => agent.Subagent));
            var count = Math.Max(Math.Max(seen, t3Agents.Count), children);
            var before = current.GetValueOrDefault(key, Idle);
            var after = new Reading(AgentScan.Next(before.State, count), count, children);
            working |= after.State == AgentState.Working;
            if (after == before) { continue; }
            current[key] = after;
            changed = true;
        }
        // Only working agents can go quiet, so only they need watching for it.
        if (working) { quiet!.Start(); } else { quiet!.Stop(); }
        if (changed) { Changed?.Invoke(null, EventArgs.Empty); }
    }
}

/// <summary>The Mac popover's Agents card (v1.0.135): a row per dashboard provider. Codex, Claude Code and Gemini show whether
/// agents are working now and how many; the others are read for quota only. It redraws when AgentActivity changes,
/// without rebuilding the page.</summary>
internal sealed class AgentsCard : ContentControl
{
    private List<ProviderInfo> shown = [];

    internal AgentsCard()
    {
        Loaded += (_, _) => { AgentActivity.Changed += Redraw; Draw(); };
        Unloaded += (_, _) => AgentActivity.Changed -= Redraw;
    }

    private void Redraw(object? sender, EventArgs e) => Draw();

    /// <summary>Lays out a row for each provider on the dashboard, in dashboard order.</summary>
    internal void Show(IEnumerable<ProviderInfo> providers)
    {
        shown = providers.ToList();
        Draw();
    }

    private void Draw()
    {
        var panel = new StackPanel();
        panel.Children.Add(Theme.Label("Agents", 11, Theme.Secondary, bold: true));
        foreach (var provider in shown)
        {
            var watched = AgentActivity.Watches(provider.Key);
            var reading = AgentActivity.For(provider.Key);
            var row = new DockPanel { Margin = new Thickness(0, 8, 0, 0), MinHeight = 20 };
            var (text, tone, tip) = !watched
                ? ("Quota only", Theme.Secondary, $"{provider.Name}: quota is read, agent activity is not")
                : reading.State switch
                {
                    AgentState.Working => (reading.WorkingText, Theme.Text, $"{provider.Name}: {reading.WorkingText}"),
                    AgentState.Finished => ("Finished", Theme.Safe, $"{provider.Name}: last run finished"),
                    _ => ("Idle", Theme.Tertiary, $"{provider.Name}: idle, nothing running"),
                };
            var status = Theme.Number(text, 11, tone, bold: true);
            DockPanel.SetDock(status, Dock.Right);
            row.Children.Add(status);
            row.Children.Add(Mark(provider, watched, reading.State == AgentState.Working));
            row.Children.Add(Theme.Label(provider.Name, 11.5, Theme.Text, bold: true));
            row.ToolTip = tip;
            row.Background = Media.Brushes.Transparent;
            panel.Children.Add(row);
            foreach (var group in AgentActivity.Details(provider.Key).GroupBy(agent => agent))
            {
                var line = new DockPanel { Margin = new Thickness(25, 3, 0, 0) };
                var role = (group.Key.Subagent ? "Subagent" : "Agent") + (group.Count() > 1 ? $" ×{group.Count()}" : "");
                var kind = Theme.Label(role, 10.5, Theme.Tertiary);
                DockPanel.SetDock(kind, Dock.Right);
                line.Children.Add(kind);
                line.Children.Add(Theme.Label(group.Key.Model.Length > 0 ? group.Key.Model : "Model not reported", 10.5, Theme.Secondary));
                panel.Children.Add(line);
            }
        }
        Content = Theme.CardOf(panel);
    }

    /// <summary>The provider's own logo: in its colour and pulsing while agents work, as the Mac lights its marks;
    /// in its colour and still for quota-only providers; muted when nothing runs.</summary>
    private static UIElement Mark(ProviderInfo provider, bool watched, bool working)
    {
        var mark = !watched || working
            ? Logos.For(provider.Key, DashboardWindow.ProviderBrush(provider))
            : Logos.For(provider.Key, Theme.Fade(Theme.Text, 0.44));
        mark.Width = mark.Height = 16;
        mark.Margin = new Thickness(0, 0, 9, 0);
        if (working && SystemParameters.ClientAreaAnimation)
        {
            mark.BeginAnimation(OpacityProperty, new DoubleAnimation(1, 0.35, TimeSpan.FromSeconds(0.9)) { AutoReverse = true, RepeatBehavior = RepeatBehavior.Forever, EasingFunction = new SineEase() });
        }
        return mark;
    }
}
