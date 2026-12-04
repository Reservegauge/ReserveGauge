using System.Drawing;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Automation;

namespace ReserveGauge.Windows;

/// <param name="At">Top-left in device pixels.</param>
/// <param name="Look">Which of the offered sizes fits.</param>
/// <param name="Off">Whether it lies outside the taskbar.</param>
internal readonly record struct Spot(Point At, int Look, bool Off);

/// <summary>Where the strip belongs: inside the primary taskbar, immediately left of the notification area.
/// All rectangles are in device pixels.</summary>
internal static class Taskbar
{
    private const int Gap = 8;

    /// <summary>The best home for the readings, or null when they should not be on screen. They never cover an
    /// app button: the first look that fits a free stretch of the taskbar wins, else the first sits just off it.</summary>
    /// <param name="looks">The sizes the readings can be drawn at, most preferred first.</param>
    /// <param name="offset">For a dragged position: the left edge as a fraction of the taskbar's width.</param>
    internal static Spot? Fit(Rectangle screen, Rectangle bar, Rectangle? tray, IReadOnlyList<Size> looks, bool fullScreenAppInFront,
        IReadOnlyList<Rectangle>? buttons = null, StripPosition position = StripPosition.Auto, double offset = 0)
    {
        if (fullScreenAppInFront || bar.Width < bar.Height) { return null; }
        // An auto-hidden taskbar is parked almost entirely off screen.
        if (Rectangle.Intersect(screen, bar).Height < bar.Height / 2) { return null; }
        var end = tray is { Width: > 0 } t && t.Left > bar.Left && t.Left < bar.Right ? t.Left : bar.Right - 330;
        var free = Free(bar, end, buttons ?? []);
        int Dragged(int width) => Math.Clamp(bar.Left + (int)Math.Round(offset * bar.Width), bar.Left, Math.Max(bar.Left, end - width));

        for (var look = 0; look < looks.Count && position != StripPosition.Above; look++)
        {
            var size = looks[look];
            var roomy = free.Where(f => f.End - f.Start >= size.Width + Gap).ToList();
            // Beside the clock they hug the tray; anywhere further left they start where the space does.
            int Aligned((int Start, int End) f) => f.End == end ? f.End - size.Width - Gap : f.Start + Gap;
            int? left = position switch
            {
                StripPosition.Right => roomy.Where(f => f.End == end).Select(f => (int?)(f.End - size.Width - Gap)).FirstOrDefault(),
                StripPosition.Left => roomy.Where(f => f.Start < bar.Left + bar.Width / 2).Select(f => (int?)(f.Start + Gap)).FirstOrDefault(),
                StripPosition.Custom => Settle(free, Dragged(size.Width), size.Width),
                _ => roomy.AsEnumerable().Reverse().Select(f => (int?)Aligned(f)).FirstOrDefault(),
            };
            if (left is { } x) { return new Spot(new Point(x, bar.Top + (bar.Height - size.Height) / 2), look, false); }
        }

        var first = looks[0];
        var across = position switch
        {
            StripPosition.Left => bar.Left + Gap,
            StripPosition.Custom => Dragged(first.Width),
            _ => bar.Right - first.Width - Gap,
        };
        return new Spot(new Point(across, bar.Top > screen.Top ? bar.Top - first.Height - Gap : bar.Bottom + Gap), 0, true);
    }

    /// <summary>Where a dragged strip comes to rest: where it was left, or slid up to half its width into the
    /// nearest space when it clips an app.</summary>
    private static int? Settle(List<(int Start, int End)> free, int wanted, int width) => free
        .Where(f => f.End - f.Start >= width)
        .Select(f => (int?)Math.Clamp(wanted, f.Start, f.End - width))
        .Where(x => Math.Abs(x!.Value - wanted) <= width / 2)
        .MinBy(x => Math.Abs(x!.Value - wanted));

    /// <summary>The stretches of the taskbar before the tray that no button occupies, left to right.</summary>
    private static List<(int Start, int End)> Free(Rectangle bar, int end, IReadOnlyList<Rectangle> buttons)
    {
        var free = new List<(int Start, int End)>();
        var from = bar.Left;
        // A "button" as wide as half the taskbar is a container, and one starting past the tray belongs to it.
        foreach (var b in buttons.Where(b => b.Width < bar.Width / 2 && b.Left < end && b.Bottom > bar.Top && b.Top < bar.Bottom).OrderBy(b => b.Left))
        {
            if (b.Left > from) { free.Add((from, b.Left)); }
            from = Math.Max(from, b.Right);
        }
        if (end > from) { free.Add((from, end)); }
        return free;
    }

    /// <summary>The primary taskbar, or null when there is none.</summary>
    internal static Rectangle? Bar() => FindWindow("Shell_TrayWnd", null) is var bar && bar != 0 && TryRect(bar, out var rect) ? rect : null;

    private static volatile Rectangle[] knownButtons = [];
    private static int reading;
    private static long staleUntil, lastRead;
    private static Rectangle lastBar;
    private static WinEventProc? windowWatch;

    /// <summary>Taskbar buttons only change when a window appears or goes, so the strip asks Explorer for them
    /// after that rather than every second: each answer costs Explorer about 15 ms of processor time. Reads
    /// continue for a few seconds after a change, while new buttons slide into place. Call on the UI thread.</summary>
    internal static void WatchWindows()
    {
        if (windowWatch is not null) { return; }
        windowWatch = (_, _, window, item, child, _, _) =>
        {
            if (item == 0 && child == 0 && MayHaveButton(window)) { Volatile.Write(ref staleUntil, Environment.TickCount64 + 3_000); }
        };
        // Without the hook, fall back to reading every tick.
        if (SetWinEventHook(ObjectShow, ObjectHide, 0, windowWatch, 0, 0, OutOfContext) == 0) { windowWatch = null; }
    }

    /// <summary>Windows gives a button to top-level windows that are unowned and not tool windows, or that ask for
    /// one. Windows are hidden before they are destroyed, so showing and hiding cover both ends.</summary>
    private static bool MayHaveButton(nint window)
    {
        if (GetAncestor(window, RootWindow) != window) { return false; }
        var style = GetWindowLongPtr(window, ExtendedStyle);
        return (style & AppWindow) != 0 || ((style & ToolWindow) == 0 && GetWindow(window, Owner) == 0);
    }

    /// <summary>The taskbar's buttons as last seen. Asking Explorer takes tens of milliseconds, so it
    /// happens off the UI thread and the answer is used from the next tick.</summary>
    private static Rectangle[] Buttons(nint bar, Rectangle barRect)
    {
        var now = Environment.TickCount64;
        // A moved or resized taskbar, a window that came or went, and a slow backstop for anything else.
        var due = windowWatch is null || barRect != lastBar || now < Volatile.Read(ref staleUntil) || now - lastRead > 30_000;
        if (due && Interlocked.Exchange(ref reading, 1) == 0)
        {
            lastBar = barRect;
            lastRead = now;
            _ = Task.Run(() =>
            {
                try { knownButtons = ReadButtons(bar); }
                // Explorer restarting or busy: keep the last answer and ask again next tick.
                catch (Exception e) when (e is ElementNotAvailableException or COMException or InvalidOperationException or TimeoutException) { Volatile.Write(ref lastRead, 0); }
                finally { Volatile.Write(ref reading, 0); }
            });
        }
        return knownButtons;
    }

    internal static Rectangle[] ReadButtons(nint bar)
    {
        var found = AutomationElement.FromHandle(bar).FindAll(TreeScope.Descendants,
            new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Button));
        return found.Cast<AutomationElement>()
            .Select(element => element.Current.BoundingRectangle)
            .Where(r => !r.IsEmpty && r.Width > 0 && r.Height > 0)
            .Select(r => new Rectangle((int)r.X, (int)r.Y, (int)r.Width, (int)r.Height))
            .ToArray();
    }

    /// <summary>The position right now, or null to hide. <paramref name="own"/> is the strip's own handle.</summary>
    internal static Spot? Locate(IReadOnlyList<Size> looks, nint own)
    {
        var screen = System.Windows.Forms.Screen.PrimaryScreen?.Bounds ?? Rectangle.Empty;
        var bar = FindWindow("Shell_TrayWnd", null);
        if (bar == 0 || !TryRect(bar, out var barRect)) { return null; }
        var notify = FindWindowEx(bar, 0, "TrayNotifyWnd", null);
        Rectangle? tray = notify != 0 && TryRect(notify, out var trayRect) ? trayRect : null;
        var settings = AppSettings.Current;
        return Fit(screen, barRect, tray, looks, FullScreenAppInFront(screen, own), Buttons(bar, barRect), settings.StripPosition, settings.StripOffset);
    }

    /// <summary>Whether the taskbar sits above <paramref name="own"/> in z-order, as it does after it is clicked.
    /// Checked before raising the strip, so a strip already on top is left alone.</summary>
    internal static bool Covers(nint own)
    {
        var bar = FindWindow("Shell_TrayWnd", null);
        for (var above = GetWindow(own, Previous); above != 0; above = GetWindow(above, Previous))
        {
            if (above == bar) { return true; }
        }
        return false;
    }

    /// <summary>The primary taskbar's height in device pixels, or null when there is none.</summary>
    internal static int? Height() => FindWindow("Shell_TrayWnd", null) is var bar && bar != 0 && TryRect(bar, out var rect) ? rect.Height : null;

    /// <summary>Whether Windows is drawing the taskbar light, so readings on it need dark text.</summary>
    internal static bool IsLight()
    {
        using var key = Microsoft.Win32.Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
        return key?.GetValue("SystemUsesLightTheme") is 1;
    }

    /// <summary>The strip and dashboard belong to the taskbar, not the app switcher. Hiding a window from the
    /// taskbar is not enough to keep it out of Alt+Tab; marking it a tool window is. Call before it is shown.</summary>
    internal static void KeepOutOfAltTab(System.Windows.Window window) => window.SourceInitialized += (_, _) =>
    {
        var handle = new System.Windows.Interop.WindowInteropHelper(window).Handle;
        _ = SetWindowLongPtr(handle, ExtendedStyle, (GetWindowLongPtr(handle, ExtendedStyle) | ToolWindow) & ~AppWindow);
    };

    private const int ExtendedStyle = -20;
    private const nint ToolWindow = 0x80, AppWindow = 0x40000;

    private static bool FullScreenAppInFront(Rectangle screen, nint own)
    {
        var front = GetForegroundWindow();
        if (front == 0 || front == own || !TryRect(front, out var rect) || !rect.Contains(screen)) { return false; }
        var name = new StringBuilder(64);
        _ = GetClassName(front, name, name.Capacity);
        // The desktop itself covers the screen too.
        return name.ToString() is not ("Progman" or "WorkerW" or "Shell_TrayWnd");
    }

    private static bool TryRect(nint window, out Rectangle rectangle)
    {
        var ok = GetWindowRect(window, out var r);
        rectangle = ok ? Rectangle.FromLTRB(r.Left, r.Top, r.Right, r.Bottom) : Rectangle.Empty;
        return ok;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Rect { public int Left, Top, Right, Bottom; }

    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern nint FindWindow(string className, string? title);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern nint FindWindowEx(nint parent, nint after, string className, string? title);
    [DllImport("user32.dll")] private static extern bool GetWindowRect(nint window, out Rect rect);
    [DllImport("user32.dll")] private static extern nint GetForegroundWindow();
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] private static extern nint GetWindowLongPtr(nint window, int index);
    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW")] private static extern nint SetWindowLongPtr(nint window, int index, nint value);
    private delegate void WinEventProc(nint hook, uint eventType, nint window, int item, int child, uint thread, uint time);
    private const uint ObjectShow = 0x8002, ObjectHide = 0x8003, OutOfContext = 0;
    private const uint RootWindow = 2, Previous = 3, Owner = 4;
    [DllImport("user32.dll")] private static extern nint GetWindow(nint window, uint relation);
    [DllImport("user32.dll")] private static extern nint SetWinEventHook(uint min, uint max, nint module, WinEventProc callback, uint process, uint thread, uint flags);
    [DllImport("user32.dll")] private static extern nint GetAncestor(nint window, uint flags);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassName(nint window, StringBuilder name, int capacity);
}
