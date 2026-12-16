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

    // A delegated subagent has a run of its own and a subagent row, so it is listed once, from its run. A subagent the
    // provider runs itself has only the row, which counts while the run that started it is running.
    private const string Query = """
        with active as (
            select run_id, thread_id, provider, payload_json from orchestration_v2_projection_runs
            where status in ('starting', 'running') and completed_at is null
        )
        select r.provider, json_extract(r.payload_json, '$.modelSelection.model'),
            coalesce(json_extract(t.payload_json, '$.lineage.relationshipToParent') = 'subagent', 0)
            or exists(select 1 from orchestration_v2_projection_subagents s where s.child_thread_id = r.thread_id)
        from active r left join orchestration_v2_projection_threads t on t.thread_id = r.thread_id
        union all
        select s.driver, json_extract(s.payload_json, '$.model'), 1
        from orchestration_v2_projection_subagents s
        where s.status = 'running' and s.completed_at is null
            and s.run_id in (select run_id from active)
            and (s.child_thread_id is null or s.child_thread_id not in (select thread_id from active))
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
            if (sqlite3_prepare_v2(db, Query, -1, out statement, 0) != Ok) { return agents; }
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
