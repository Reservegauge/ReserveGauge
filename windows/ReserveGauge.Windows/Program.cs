using System.Drawing;
using System.Runtime.InteropServices;
using System.Windows;
using Forms = System.Windows.Forms;

namespace ReserveGauge.Windows;

public static class Program
{
    [STAThread]
    public static void Main()
    {
        // "ReserveGauge --forecast-backtest" from a terminal prints how each forecast method scored on this PC's history.
        if (Environment.GetCommandLineArgs().Contains("--forecast-backtest", StringComparer.OrdinalIgnoreCase))
        {
            AttachConsole(-1);
            var history = SnapshotReader.Read(AppData.File("snapshots.ndjson"));
            Console.Out.Write(Environment.NewLine + ForecastBacktest.Describe(ForecastBacktest.Evaluate(history, DateTimeOffset.UtcNow)));
            return;
        }
        // A second launch opens the running copy's dashboard instead of drawing a second strip.
        using var openRequest = new EventWaitHandle(false, EventResetMode.AutoReset, @"Local\ReserveGauge.Windows.Open");
        using var onlyCopy = new Mutex(true, @"Local\ReserveGauge.Windows", out var first);
        // Started by an update: the copy it replaced is still exiting, so wait for it rather than opening its dashboard.
        if (!first && Environment.GetCommandLineArgs().Contains(Updates.AfterUpdate, StringComparer.OrdinalIgnoreCase))
        {
            try { first = onlyCopy.WaitOne(TimeSpan.FromSeconds(30)); }
            catch (AbandonedMutexException) { first = true; }
        }
        if (!first) { openRequest.Set(); return; }
        if (Environment.ProcessPath is { } running) { Updates.CleanUp(System.IO.Path.GetDirectoryName(running)!); }
        // After a crash (say the graphics driver resets), Windows starts it again, once it had run a minute.
        _ = RegisterApplicationRestart(null, RestartNotOnPatch | RestartNotOnReboot);
        if (Environment.ProcessPath is { } app) { StartMenu.Ensure(app); }
        var firstRun = !AppSettings.Exists;
        if (firstRun) { AppSettings.Current.Save(); }
        _ = new System.Windows.Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
        Forms.Application.EnableVisualStyles();
        using var application = new Forms.ApplicationContext();
        var dashboard = new DashboardWindow();
        using var tray = new Forms.NotifyIcon {
            Icon = LoadWebsiteIcon(),
            Text = dashboard.CurrentTrayText(),
            Visible = true,
            ContextMenuStrip = CreateMenu(application, dashboard)
        };

        tray.DoubleClick += (_, _) => Show(dashboard);
        AgentActivity.Start();
        var strip = new StripWindow();
        // A second click on the readings puts the dashboard away again.
        strip.Clicked += (_, _) => { if (dashboard.IsVisible) { dashboard.Hide(); } else if (!dashboard.JustClickedOff) { Show(dashboard); } };
        strip.ContextMenu = CreateStripMenu(application, dashboard);
        dashboard.TrayTextChanged += (_, text) => { tray.Text = text; strip.Update(dashboard.ReadSnapshots()); };
        // Windows shows a tray balloon as a notification.
        dashboard.AlertRaised += (_, alert) => tray.ShowBalloonTip(10_000, alert.Title, alert.Body, Forms.ToolTipIcon.None);
        tray.BalloonTipClicked += (_, _) => Show(dashboard);
        strip.Update(dashboard.ReadSnapshots());
        strip.Show();
        using var refreshTimer = new Forms.Timer { Interval = 60_000 };
        refreshTimer.Tick += async (_, _) => await dashboard.RefreshAsync();
        refreshTimer.Start();
        _ = dashboard.RefreshAsync(force: true);
        dashboard.RequestExit += (_, _) => application.ExitThread();
        var dispatcher = dashboard.Dispatcher;
        var waiting = ThreadPool.RegisterWaitForSingleObject(openRequest, (_, _) => dispatcher.BeginInvoke(() => Show(dashboard)), null, Timeout.Infinite, false);
        if (firstRun) { Show(dashboard); }
        Forms.Application.Run(application);
        waiting.Unregister(null);
    }

    [DllImport("kernel32.dll")]
    private static extern bool AttachConsole(int processId);

    private const int RestartNotOnPatch = 4, RestartNotOnReboot = 8;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    private static extern int RegisterApplicationRestart(string? commandLine, int flags);

    private static Forms.ContextMenuStrip CreateMenu(Forms.ApplicationContext application, DashboardWindow dashboard)
    {
        var menu = new Forms.ContextMenuStrip();
        menu.Items.Add("Open", null, (_, _) => Show(dashboard));
        menu.Items.Add("Settings", null, (_, _) => ShowSettings(dashboard));
        menu.Items.Add("Refresh", null, async (_, _) => await dashboard.RefreshCodexAsync());
        menu.Items.Add(new Forms.ToolStripSeparator());
        menu.Items.Add("Exit", null, (_, _) => application.ExitThread());
        return menu;
    }

    /// <summary>The right-click menu on the taskbar readings; the same choices as the tray icon's.</summary>
    private static System.Windows.Controls.ContextMenu CreateStripMenu(Forms.ApplicationContext application, DashboardWindow dashboard)
    {
        var menu = new System.Windows.Controls.ContextMenu();
        void Add(string label, Action chosen)
        {
            var item = new System.Windows.Controls.MenuItem { Header = label };
            item.Click += (_, _) => chosen();
            menu.Items.Add(item);
        }
        Add("Open", () => Show(dashboard));
        Add("Settings", () => ShowSettings(dashboard));
        Add("Refresh", () => _ = dashboard.RefreshAsync(force: true));
        menu.Items.Add(new System.Windows.Controls.Separator());
        Add("Exit", application.ExitThread);
        return menu;
    }

    private static void ShowSettings(DashboardWindow dashboard)
    {
        dashboard.OpenSettings();
        Show(dashboard);
    }

    private static void Show(Window window)
    {
        if (!window.IsVisible) { window.Show(); }
        if (window.WindowState == WindowState.Minimized) { window.WindowState = WindowState.Normal; }
        window.Activate();
    }

    private static Icon LoadWebsiteIcon()
    {
        using var stream = typeof(Program).Assembly.GetManifestResourceStream("favicon-32.png")!;
        using var bitmap = new Bitmap(stream);
        var handle = bitmap.GetHicon();
        try
        {
            using var rawIcon = Icon.FromHandle(handle);
            return (Icon)rawIcon.Clone();
        }
        finally
        {
            _ = DestroyIcon(handle);
        }
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool DestroyIcon(IntPtr handle);
}
