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
        // A second launch opens the running copy's dashboard instead of drawing a second strip.
        using var openRequest = new EventWaitHandle(false, EventResetMode.AutoReset, @"Local\ReserveGauge.Windows.Open");
        using var onlyCopy = new Mutex(true, @"Local\ReserveGauge.Windows", out var first);
        if (!first) { openRequest.Set(); return; }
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
        var strip = new StripWindow();
        strip.Clicked += (_, _) => Show(dashboard);
        dashboard.TrayTextChanged += (_, text) => { tray.Text = text; strip.Update(dashboard.ReadSnapshots()); };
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

    private static Forms.ContextMenuStrip CreateMenu(Forms.ApplicationContext application, DashboardWindow dashboard)
    {
        var menu = new Forms.ContextMenuStrip();
        menu.Items.Add("Open", null, (_, _) => Show(dashboard));
        menu.Items.Add("Refresh", null, async (_, _) => await dashboard.RefreshCodexAsync());
        menu.Items.Add(new Forms.ToolStripSeparator());
        menu.Items.Add("Exit", null, (_, _) => application.ExitThread());
        return menu;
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
