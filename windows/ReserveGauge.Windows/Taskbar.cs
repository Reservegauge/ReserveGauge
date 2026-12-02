using System.Drawing;
using System.Runtime.InteropServices;
using System.Text;

namespace ReserveGauge.Windows;

/// <summary>Where the strip belongs: inside the primary taskbar, immediately left of the notification area.
/// All rectangles are in device pixels.</summary>
internal static class Taskbar
{
    private const int Gap = 8;

    /// <summary>Top-left for a strip of this size, or null when it should not be on screen.</summary>
    internal static Point? Place(Rectangle screen, Rectangle bar, Rectangle? tray, Size strip, bool fullScreenAppInFront)
    {
        if (fullScreenAppInFront || bar.Width < bar.Height) { return null; }
        // An auto-hidden taskbar is parked almost entirely off screen.
        if (Rectangle.Intersect(screen, bar).Height < bar.Height / 2) { return null; }
        var right = tray is { Width: > 0 } t && t.Left > bar.Left && t.Left < bar.Right ? t.Left : bar.Right - 330;
        var left = right - strip.Width - Gap;
        return left < bar.Left ? null : new Point(left, bar.Top + (bar.Height - strip.Height) / 2);
    }

    /// <summary>The position right now, or null to hide. <paramref name="own"/> is the strip's own handle.</summary>
    internal static Point? Locate(Size strip, nint own)
    {
        var screen = System.Windows.Forms.Screen.PrimaryScreen?.Bounds ?? Rectangle.Empty;
        var bar = FindWindow("Shell_TrayWnd", null);
        if (bar == 0 || !TryRect(bar, out var barRect)) { return null; }
        var notify = FindWindowEx(bar, 0, "TrayNotifyWnd", null);
        Rectangle? tray = notify != 0 && TryRect(notify, out var trayRect) ? trayRect : null;
        return Place(screen, barRect, tray, strip, FullScreenAppInFront(screen, own));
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
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassName(nint window, StringBuilder name, int capacity);
}
