using System.IO;
using System.Text.Json;
using System.Text.Json.Serialization;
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

    /// <summary>As the Mac's demoMode: generated example data everywhere, no polling, nothing written to history.</summary>
    public bool DemoMode { get; set; }
    /// <summary>The Mac's notificationsEnabled: the master switch for every alert. Off by default, as on the Mac.</summary>
    public bool AlertsEnabled { get; set; }
    /// <summary>The Mac's notifyUsageWarnings: usage, pace and run-out warnings.</summary>
    public bool AlertUsageWarnings { get; set; } = true;
    /// <summary>The Mac's notifyOnReset: a reminder when a quota window's reset is due.</summary>
    public bool AlertOnReset { get; set; } = true;
    /// <summary>The Mac's notificationsSnoozedUntil: alerts are silent until then. Null means not snoozed.</summary>
    public DateTimeOffset? AlertsSnoozedUntil { get; set; }
    /// <summary>The Mac's "Show activity in the menu bar": taskbar marks light up and move while agents work.
    /// On by default, as Windows has always shown it.</summary>
    public bool TaskbarActivity { get; set; } = true;
    /// <summary>The Mac's showSpendTracking: estimated spend in Daily usage.</summary>
    public bool ShowSpendTracking { get; set; } = true;
    /// <summary>The Mac's currencyGBP: spend in pounds; off shows US dollars.</summary>
    public bool SpendInGbp { get; set; } = true;
    /// <summary>The Mac's showAntigravityPartnerModels: Antigravity's Claude and GPT quota on the dashboard card, forecasts
    /// and alerts. Off by default, as on the Mac. The taskbar always counts it.</summary>
    public bool ShowAntigravityPartnerModels { get; set; }

    /// <summary>Keys this version does not know, such as ones a newer version wrote, kept so a save never drops them.</summary>
    [JsonExtensionData]
    public Dictionary<string, JsonElement>? OtherKeys { get; set; }

    internal bool AlertsSnoozed(DateTimeOffset now) => AlertsSnoozedUntil is { } until && now < until;

    private static string FilePath => AppData.File("settings.json");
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

/// <summary>The app's own folder under %LOCALAPPDATA%. The tests point it at a temporary folder before anything reads it.</summary>
internal static class AppData
{
    internal static string Folder { get; set; } = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "ReserveGauge");
    internal static string File(string name) => Path.Combine(Folder, name);
}

/// <summary>
/// A Start menu entry, so ReserveGauge can be found and reopened like any app. Written on each launch when missing
/// or pointing at an old copy, so it follows the app when its folder moves.
/// </summary>
internal static class StartMenu
{
    internal static string Folder { get; set; } = Environment.GetFolderPath(Environment.SpecialFolder.Programs);

    internal static string ShortcutPath => Path.Combine(Folder, "ReserveGauge.lnk");

    /// <summary>Returns true when it wrote the shortcut. Never throws: a missing entry must not stop the app starting.</summary>
    internal static bool Ensure(string app)
    {
        try
        {
            if (Target(ShortcutPath) is { } current && string.Equals(current, app, StringComparison.OrdinalIgnoreCase)) { return false; }
            Directory.CreateDirectory(Folder);
            dynamic shell = Activator.CreateInstance(Type.GetTypeFromProgID("WScript.Shell")!)!;
            var link = shell.CreateShortcut(ShortcutPath);
            link.TargetPath = app;
            link.WorkingDirectory = Path.GetDirectoryName(app);
            link.IconLocation = app + ",0";
            link.Description = "AI coding usage limits and forecasts";
            link.Save();
            return true;
        }
        catch (Exception exception) when (exception is System.Runtime.InteropServices.COMException or IOException or UnauthorizedAccessException or Microsoft.CSharp.RuntimeBinder.RuntimeBinderException)
        {
            return false;
        }
    }

    internal static string? Target(string shortcut)
    {
        if (!File.Exists(shortcut)) { return null; }
        dynamic shell = Activator.CreateInstance(Type.GetTypeFromProgID("WScript.Shell")!)!;
        return (string?)shell.CreateShortcut(shortcut).TargetPath;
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
