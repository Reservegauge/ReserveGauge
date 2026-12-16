using System.IO;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace ReserveGauge.Windows;

/// <summary>Installs local activity hooks for Claude Code turns and standalone Claude Code and Codex subagents.
/// Only ReserveGauge commands are removed. Existing provider settings are backed up before the first edit.</summary>
internal static class ClaudeHooks
{
    internal const string ScriptName = "reservegauge-activity.ps1";

    private static readonly string[] TurnEvents = ["UserPromptSubmit", "Notification", "Stop", "SessionEnd"];
    private static readonly string[] ClaudeEvents = [.. TurnEvents, "SubagentStart", "SubagentStop"];
    private static readonly string[] CodexEvents = ["SubagentStart", "SubagentStop", "SessionEnd"];

    internal static string CodexSettingsPath => Path.Combine(
        Environment.GetEnvironmentVariable("CODEX_HOME") is { Length: > 0 } home
            ? home : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".codex"), "hooks.json");

    internal static string SubagentsFolder(string provider) =>
        Path.Combine(Path.GetDirectoryName(RecordsFolder)!, "subagents", provider);

    internal static string SettingsPath => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".claude", "settings.json");

    internal static string ScriptPath => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "ReserveGauge", "hooks", ScriptName);

    /// <summary>Where the hook leaves one record per Claude Code session.</summary>
    internal static string RecordsFolder => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "ReserveGauge", "activity", "claude-sessions");

    /// <summary>Windows PowerShell is on every PC, and the same form already runs the status-line bridge.</summary>
    internal static string Command(string script) => $"powershell -NoProfile -ExecutionPolicy Bypass -File \"{script.Replace('\\', '/')}\"";

    internal static bool IsInstalled(string? settingsPath = null) =>
        Installed(settingsPath ?? SettingsPath, TurnEvents, IsOurs);

    internal static bool SubagentsInstalled(string? settingsPath = null) =>
        Installed(settingsPath ?? SettingsPath, ClaudeEvents, IsOurs);

    internal static bool CodexInstalled(string? settingsPath = null) =>
        Installed(settingsPath ?? CodexSettingsPath, CodexEvents, IsCodex);

    private static bool Installed(string path, string[] events, Func<JsonNode?, bool> owns) =>
        Read(path) is { } settings && settings["hooks"] is JsonObject hooks
        && events.All(name => hooks[name] is JsonArray groups
            && groups.Any(group => group is JsonObject obj && obj["hooks"] is JsonArray entries && entries.Any(owns)));

    internal static string? Install(string? settingsPath = null, string? scriptPath = null)
    {
        var script = scriptPath ?? ScriptPath;
        return DeployScript(script) ?? Edit(settingsPath ?? SettingsPath, ClaudeEvents, IsOurs, Command(script));
    }

    internal static string? Uninstall(string? settingsPath = null) => Edit(settingsPath ?? SettingsPath, ClaudeEvents, IsOurs, null);

    internal static string? SetCodex(bool enabled, string? settingsPath = null, string? scriptPath = null)
    {
        var script = scriptPath ?? ScriptPath;
        var path = settingsPath ?? CodexSettingsPath;
        return enabled
            ? DeployScript(script) ?? Edit(path, CodexEvents, IsCodex, Command(script) + " -Provider codex")
            : Edit(path, CodexEvents, IsCodex, null);
    }

    private static string? DeployScript(string path)
    {
        var temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            using (var source = typeof(ClaudeHooks).Assembly.GetManifestResourceStream(ScriptName) ?? throw new IOException("The hook script is missing from the app."))
            using (var target = File.Create(temporary)) { source.CopyTo(target); }
            File.Move(temporary, path, overwrite: true);
            return null;
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { return "Could not write the ReserveGauge hook script."; }
        finally { try { File.Delete(temporary); } catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { } }
    }

    private static bool IsOurs(JsonNode? entry) => RunsReserveGaugeScript(entry, "");
    private static bool IsCodex(JsonNode? entry) => RunsReserveGaugeScript(entry, " -Provider codex");

    private static bool RunsReserveGaugeScript(JsonNode? entry, string arguments)
    {
        if (entry is not JsonObject hook || hook["type"]?.GetValueKind() != JsonValueKind.String
            || (string?)hook["type"] != "command" || hook["command"]?.GetValueKind() != JsonValueKind.String) { return false; }
        var command = ((string)hook["command"]!).Replace('\\', '/');
        var prefix = Command("");
        prefix = prefix[..^1];
        var suffix = "/ReserveGauge/hooks/" + ScriptName + "\"" + arguments;
        return command.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)
            && command.EndsWith(suffix, StringComparison.OrdinalIgnoreCase)
            && !command[prefix.Length..(command.Length - arguments.Length - 1)].Contains('"');
    }

    private static JsonObject? Read(string path)
    {
        try { return File.Exists(path) ? JsonNode.Parse(File.ReadAllText(path)) as JsonObject : null; }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or JsonException) { return null; }
    }

    private static string? Edit(string path, string[] events, Func<JsonNode?, bool> owns, string? command)
    {
        string? original;
        JsonObject settings;
        try
        {
            original = File.Exists(path) ? File.ReadAllText(path) : null;
            if (original is null) { if (command is null) { return null; } settings = []; }
            else if (JsonNode.Parse(original) is JsonObject parsed) { settings = parsed; }
            else { return "The provider hook file is not a JSON object, so it was left alone."; }
        }
        catch (JsonException) { return "The provider hook file could not be read, so it was left alone."; }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { return "The provider hook file could not be opened."; }

        if (settings["hooks"] is not (null or JsonObject)) { return "The provider hooks setting has an unexpected shape, so it was left alone."; }
        var hooks = settings["hooks"] as JsonObject ?? [];
        var changed = false;
        foreach (var name in events)
        {
            if (hooks[name] is not (null or JsonArray)) { return $"The provider’s {name} hooks have an unexpected shape, so they were left alone."; }
            var groups = hooks[name] as JsonArray ?? [];
            // Drop our entries (an older script path included), and any group they leave empty.
            foreach (var group in groups.ToList())
            {
                if (group is not JsonObject obj || obj["hooks"] is not JsonArray entries) { continue; }
                var mine = entries.Where(owns).ToList();
                changed |= mine.Count > 0;
                foreach (var entry in mine) { entries.Remove(entry); }
                if (mine.Count > 0 && entries.Count == 0) { groups.Remove(group); }
            }
            if (command is not null)
            {
                changed = true;
                groups.Add(new JsonObject { ["hooks"] = new JsonArray(new JsonObject { ["type"] = "command", ["command"] = command, ["timeout"] = 10 }) });
            }
            if (groups.Count == 0) { hooks.Remove(name); } else if (hooks[name] is null) { hooks[name] = groups; }
        }
        if (!changed) { return null; }
        if (hooks.Count == 0) { settings.Remove("hooks"); } else if (settings["hooks"] is null) { settings["hooks"] = hooks; }

        var text = settings.ToJsonString(new JsonSerializerOptions { WriteIndented = true });
        if (text == original) { return null; }
        try
        {
            // The provider may have saved the file since it was read: never write over that.
            if ((File.Exists(path) ? File.ReadAllText(path) : null) != original) { return "The provider settings changed while being updated. Try again."; }
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            var backup = path + ".reservegauge-activity-backup";
            if (original is not null && !File.Exists(backup)) { File.Copy(path, backup); }
            var temporary = path + ".reservegauge.tmp";
            File.WriteAllText(temporary, text, new UTF8Encoding(false));
            File.Move(temporary, path, overwrite: true);
            return null;
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { return "The provider hook file could not be saved."; }
    }
}
