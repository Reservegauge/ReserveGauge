using System.IO;
using System.Text.Json;
using Microsoft.Win32;

namespace ReserveGauge.Windows;

/// <summary>Where on the taskbar the readings go. Custom is wherever they were dragged to.</summary>
internal enum StripPosition { Auto, Left, Right, Above, Custom }

/// <summary>How much the readings say. Auto takes the fullest that fits.</summary>
internal enum StripSize { Auto, Full, Short, Compact, Tiny }

internal enum StripSpacing { Tight, Normal, Roomy }

/// <summary>One quota provider: how it is named, drawn and connected.</summary>
internal sealed record ProviderInfo(string Key, string Name, string ShortName, string Colour, string LightColour, string Source, string HowToConnect)
{
    /// <summary>The short name the dashboard sections use, as the Mac's: Gemini quota is shown as Antigravity.</summary>
    internal string DashboardName => Key == "gemini" ? "Antigravity" : ShortName;

    internal static readonly ProviderInfo[] All =
    [
        new("codex", "Codex", "Codex", "22D3EE", "0A5668", "app-server", "Install the Codex app or CLI and sign in."),
        new("claude", "Claude Code", "Claude", "F08A5D", "8C3310", "account", "Open Claude Code and sign in."),
        new("grok", "Grok", "Grok", "C7D0DB", "374151", "billing", "Run: grok login --oauth"),
        new("gemini", "Google Antigravity", "Gemini", "A78BFA", "4C1D95", "CLI", "Install the Antigravity CLI, run agy and sign in."),
    ];
}

internal sealed class ProviderSettings
{
    public bool Enabled { get; set; } = true;
    public bool OnDashboard { get; set; } = true;
    public bool OnStrip { get; set; } = true;
}

/// <summary>Display choices, saved beside the snapshots. A missing or damaged file means defaults.</summary>
internal sealed class AppSettings
{
    public bool ShowRemaining { get; set; } = true;
    /// <summary>True: the strip shows each provider's longest window. False: its shortest.</summary>
    public bool StripShowsLongWindow { get; set; } = true;
    public StripPosition StripPosition { get; set; }
    /// <summary>The dragged left edge, as a fraction of the taskbar's width.</summary>
    public double StripOffset { get; set; }
    public StripSize StripSize { get; set; }
    public StripSpacing StripSpacing { get; set; } = StripSpacing.Normal;
    public Dictionary<string, ProviderSettings> Providers { get; set; } = new();
    /// <summary>Dashboard sections switched off, by key, as the Mac's hiddenDashboardSections. Empty shows them all.</summary>
    public List<string> HiddenSections { get; set; } = [];

    /// <summary>The Mac's dashboard sections that Windows has, in dashboard order, with the Mac's labels.</summary>
    internal static readonly (string Key, string Label)[] Sections =
        [("agents", "Agents"), ("forecast", "Forecast"), ("scenarios", "What-ifs"), ("recommendations", "Recommendations"), ("extraUsage", "Extra usage"), ("trends", "Trends"), ("dailyUsage", "Daily usage")];

    internal bool Shows(string section) => !HiddenSections.Contains(section);

    private static readonly string FilePath = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "ReserveGauge", "settings.json");
    internal static AppSettings Current { get; } = Load(FilePath);
    internal static bool Exists => File.Exists(FilePath);

    internal ProviderSettings For(string key)
    {
        if (!Providers.TryGetValue(key, out var value) || value is null) { Providers[key] = value = new ProviderSettings(); }
        return value;
    }

    /// <summary>"76% left" or "24% used", following the user's choice.</summary>
    internal double Meter(double used) => ShowRemaining ? 100 - used : used;
    internal string Noun => ShowRemaining ? "left" : "used";

    internal static AppSettings Load(string path)
    {
        try
        {
            if (File.Exists(path) && JsonSerializer.Deserialize<AppSettings>(File.ReadAllText(path)) is { Providers: not null } saved) { return saved; }
        }
        catch (Exception exception) when (exception is JsonException or IOException or UnauthorizedAccessException) { }
        return new AppSettings();
    }

    /// <summary>False when the file could not be written.</summary>
    internal bool Save() => Save(FilePath);

    internal bool Save(string path)
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            var temporary = path + ".tmp";
            File.WriteAllText(temporary, JsonSerializer.Serialize(this, new JsonSerializerOptions { WriteIndented = true }));
            File.Move(temporary, path, overwrite: true);
            return true;
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { return false; }
    }
}

/// <summary>The per-user Run entry is the record of "Start with Windows".</summary>
internal static class Startup
{
    private const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string Name = "ReserveGauge";

    internal static bool IsEnabled
    {
        get { using var key = Registry.CurrentUser.OpenSubKey(RunKey); return key?.GetValue(Name) is not null; }
    }

    internal static void Set(bool enabled)
    {
        using var key = Registry.CurrentUser.CreateSubKey(RunKey);
        if (enabled) { key.SetValue(Name, $"\"{Environment.ProcessPath}\""); } else { key.DeleteValue(Name, throwOnMissingValue: false); }
    }
}
