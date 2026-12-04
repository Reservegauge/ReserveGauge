using System.IO;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace ReserveGauge.Windows;

/// <summary>Adds and removes the Claude Code hooks that tell ReserveGauge when a turn starts and stops, as the Mac's
/// ClaudeActivityHookInstaller does. Without them an agent counts as working only while its transcript is being
/// written, so a long quiet tool call reads as finished.
///
/// It only ever touches the <c>hooks</c> key of ~/.claude/settings.json, keeps every other hook, recognises its own
/// entries by the script they run, backs the file up once before its first change, and refuses a file it cannot
/// read as a JSON object rather than overwrite it.</summary>
internal static class ClaudeHooks
{
    internal const string ScriptName = "reservegauge-activity.ps1";

    private static readonly string[] Events = ["UserPromptSubmit", "Notification", "Stop", "SessionEnd"];

    internal static string SettingsPath => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".claude", "settings.json");

    internal static string ScriptPath => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "ReserveGauge", "hooks", ScriptName);

    /// <summary>Where the hook leaves one record per Claude Code session.</summary>
    internal static string RecordsFolder => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "ReserveGauge", "activity", "claude-sessions");

    /// <summary>Windows PowerShell is on every PC, and the same form already runs the status-line bridge.</summary>
    internal static string Command(string script) => $"powershell -NoProfile -ExecutionPolicy Bypass -File \"{script.Replace('\\', '/')}\"";

    internal static bool IsInstalled(string? settingsPath = null) =>
        Read(settingsPath ?? SettingsPath) is { } settings && settings["hooks"] is JsonObject hooks
        && Events.All(name => hooks[name] is JsonArray groups && groups.Any(group => group?["hooks"] is JsonArray entries && entries.Any(IsOurs)));

    /// <summary>Writes the hook script and registers it. Returns null on success, or why it could not.</summary>
    internal static string? Install(string? settingsPath = null, string? scriptPath = null)
    {
        var script = scriptPath ?? ScriptPath;
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(script)!);
            using (var source = typeof(ClaudeHooks).Assembly.GetManifestResourceStream(ScriptName) ?? throw new IOException("The hook script is missing from the app."))
            using (var target = File.Create(script)) { source.CopyTo(target); }
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { return "Could not write the hook script."; }
        return Edit(settingsPath ?? SettingsPath, Command(script));
    }

    /// <summary>Removes only ReserveGauge's entries. Returns null on success, or why it could not.</summary>
    internal static string? Uninstall(string? settingsPath = null) => Edit(settingsPath ?? SettingsPath, null);

    /// <summary>Ours is a command running this script, from wherever it was installed.</summary>
    private static bool IsOurs(JsonNode? entry) =>
        entry?["type"]?.GetValueKind() == JsonValueKind.String && (string?)entry["type"] == "command"
        && entry["command"]?.GetValueKind() == JsonValueKind.String
        && ((string?)entry["command"])!.Contains("/ReserveGauge/hooks/" + ScriptName, StringComparison.OrdinalIgnoreCase);

    private static JsonObject? Read(string path)
    {
        try { return File.Exists(path) ? JsonNode.Parse(File.ReadAllText(path)) as JsonObject : null; }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or JsonException) { return null; }
    }

    private static string? Edit(string path, string? command)
    {
        string? original;
        JsonObject settings;
        try
        {
            original = File.Exists(path) ? File.ReadAllText(path) : null;
            if (original is null) { if (command is null) { return null; } settings = []; }
            else if (JsonNode.Parse(original) is JsonObject parsed) { settings = parsed; }
            else { return "Claude Code's settings.json is not a JSON object, so it was left alone."; }
        }
        catch (JsonException) { return "Claude Code's settings.json could not be read, so it was left alone."; }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { return "Claude Code's settings.json could not be opened."; }

        if (settings["hooks"] is not (null or JsonObject)) { return "Claude Code's hooks setting has an unexpected shape, so it was left alone."; }
        var hooks = settings["hooks"] as JsonObject ?? [];
        foreach (var name in Events)
        {
            if (hooks[name] is not (null or JsonArray)) { return $"Claude Code's {name} hooks have an unexpected shape, so they were left alone."; }
            var groups = hooks[name] as JsonArray ?? [];
            // Drop our entries (an older script path included), and any group they leave empty.
            foreach (var group in groups.ToList())
            {
                if (group?["hooks"] is not JsonArray entries) { continue; }
                var mine = entries.Where(IsOurs).ToList();
                foreach (var entry in mine) { entries.Remove(entry); }
                if (mine.Count > 0 && entries.Count == 0) { groups.Remove(group); }
            }
            if (command is not null)
            {
                groups.Add(new JsonObject { ["hooks"] = new JsonArray(new JsonObject { ["type"] = "command", ["command"] = command, ["timeout"] = 10 }) });
            }
            if (groups.Count == 0) { hooks.Remove(name); } else if (hooks[name] is null) { hooks[name] = groups; }
        }
        if (hooks.Count == 0) { settings.Remove("hooks"); } else if (settings["hooks"] is null) { settings["hooks"] = hooks; }

        var text = settings.ToJsonString(new JsonSerializerOptions { WriteIndented = true });
        if (text == original) { return null; }
        try
        {
            // Claude Code may have saved the file since it was read: never write over that.
            if ((File.Exists(path) ? File.ReadAllText(path) : null) != original) { return "Claude Code's settings changed while being updated. Try again."; }
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            var backup = path + ".reservegauge-activity-backup";
            if (original is not null && !File.Exists(backup)) { File.Copy(path, backup); }
            var temporary = path + ".reservegauge.tmp";
            File.WriteAllText(temporary, text, new UTF8Encoding(false));
            File.Move(temporary, path, overwrite: true);
            return null;
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { return "Claude Code's settings.json could not be saved."; }
    }
}
