using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text.Json;

namespace ReserveGauge.Windows;

/// <summary>One agent T3 Code has running. The model is empty when T3 did not record it.</summary>
internal sealed record T3Agent(string Provider, string Model, bool Subagent);

/// <summary>The agents T3 Code says are running. A transcript can sit silent, or end on a reply, while a command is still
/// running, so T3's own run and subagent lists are read as well. Only the provider, model and whether it is a
/// subagent are read, never titles or conversation content.
/// Uses the SQLite that ships with Windows.</summary>
internal static class T3Runs
{
    private static string Folder => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".t3", "userdata");

    /// <summary>Running agents. Empty when T3 Code is closed: its database may still list runs.</summary>
    internal static List<T3Agent> Active()
    {
        try
        {
            using var runtime = JsonDocument.Parse(File.ReadAllText(Path.Combine(Folder, "server-runtime.json")));
            using var server = Process.GetProcessById(runtime.RootElement.GetProperty("pid").GetInt32());
            return Read(Path.Combine(Folder, "statev2.sqlite"));
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or JsonException
            or KeyNotFoundException or InvalidOperationException or FormatException or ArgumentException) { return []; }
    }

    private const string Runs = """
        select provider, thread_id, max(json_extract(payload_json, '$.modelSelection.model')) as model
        from orchestration_v2_projection_runs
        where status in ('starting', 'running') and completed_at is null
        group by provider, thread_id
        """;

    // Use the child thread as the identity when a delegated run also appears in the child projection.
    // A native child has its own subagent ID even when it shares its parent's provider thread.
    private static readonly string Query = $"""
        with runs as ({Runs}), children as (
            select provider, child_thread_id,
                coalesce('thread:' || child_thread_id, 'native:' || subagent_id) as agent,
                max(json_extract(payload_json, '$.model')) as model
            from orchestration_v2_projection_subagents
            where status = 'running' and completed_at is null
            group by provider, child_thread_id, agent
        )
        select r.provider, r.model, 0
        from runs r
        where not exists (
            select 1 from children c where c.provider = r.provider and c.child_thread_id = r.thread_id
        )
        union all
        select c.provider, coalesce(r.model, c.model), 1
        from children c left join runs r on c.provider = r.provider and c.child_thread_id = r.thread_id
        """;

    private const string RunsOnly = "select provider, model, 0 from (" + Runs + ")";

    private const string LegacyRuns = """
        select provider, max(json_extract(payload_json, '$.modelSelection.model')), 0
        from orchestration_v2_projection_runs where status in ('starting', 'running')
        group by provider, thread_id
        """;

    /// <summary>Lists running agents in a T3 database. A missing, locked or differently shaped database lists none.</summary>
    internal static List<T3Agent> Read(string database)
    {
        var agents = new List<T3Agent>();
        nint db = 0, statement = 0;
        try
        {
            if (sqlite3_open_v2(database, out db, ReadOnly, 0) != Ok) { return agents; }
            _ = sqlite3_busy_timeout(db, 200);
            if (!Prepare(Query) && !Prepare(RunsOnly) && !Prepare(LegacyRuns)) { return agents; }

            bool Prepare(string query)
            {
                if (statement != 0) { _ = sqlite3_finalize(statement); }
                return sqlite3_prepare_v2(db, query, -1, out statement, 0) == Ok;
            }
            while (sqlite3_step(statement) == Row)
            {
                var provider = Marshal.PtrToStringUTF8(sqlite3_column_text(statement, 0)) switch
                {
                    "claudeAgent" => "claude",
                    "codex" => "codex",
                    "antigravity" => "gemini",
                    _ => null,
                };
                if (provider is not null) { agents.Add(new(provider, Marshal.PtrToStringUTF8(sqlite3_column_text(statement, 1)) ?? "", sqlite3_column_int(statement, 2) != 0)); }
            }
        }
        catch (Exception exception) when (exception is DllNotFoundException or EntryPointNotFoundException) { }
        finally
        {
            if (statement != 0) { _ = sqlite3_finalize(statement); }
            if (db != 0) { _ = sqlite3_close(db); }
        }
        return [.. agents.OrderBy(agent => agent.Subagent).ThenBy(agent => agent.Model, StringComparer.Ordinal)];
    }

    private const int Ok = 0, Row = 100, ReadOnly = 1;
    private const string Library = "winsqlite3.dll";

    [DllImport(Library)] private static extern int sqlite3_open_v2([MarshalAs(UnmanagedType.LPUTF8Str)] string filename, out nint db, int flags, nint vfs);
    [DllImport(Library)] private static extern int sqlite3_busy_timeout(nint db, int milliseconds);
    [DllImport(Library)] private static extern int sqlite3_prepare_v2(nint db, [MarshalAs(UnmanagedType.LPUTF8Str)] string sql, int length, out nint statement, nint tail);
    [DllImport(Library)] private static extern int sqlite3_step(nint statement);
    [DllImport(Library)] private static extern nint sqlite3_column_text(nint statement, int column);
    [DllImport(Library)] private static extern int sqlite3_column_int(nint statement, int column);
    [DllImport(Library)] private static extern int sqlite3_finalize(nint statement);
    [DllImport(Library)] private static extern int sqlite3_close(nint db);
}
