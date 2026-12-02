using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Shell;
using Media = System.Windows.Media;

namespace ReserveGauge.Windows;

/// <summary>Windows 11's own acrylic blur behind a borderless window. Older builds keep the solid look.
/// With transparency effects switched off in Windows, the system paints a solid fallback itself.</summary>
internal static class Glass
{
    private const int DarkMode = 20, CornerPreference = 33, BackdropType = 38;
    private const int Round = 2, Acrylic = 3;

    /// <summary>The backdrop attribute arrived in Windows 11 22H2.</summary>
    private static bool Supported => Environment.OSVersion.Version.Build >= 22621;

    /// <summary>Call before the window is shown. <paramref name="painted"/> receives true once the blur is on,
    /// or false when the window should stay solid.</summary>
    internal static void Attach(Window window, Action<bool> painted)
    {
        if (!Supported) { window.AllowsTransparency = true; painted(false); return; }
        // A zero-caption chrome over a full glass frame lets the backdrop fill the client area.
        WindowChrome.SetWindowChrome(window, new WindowChrome { GlassFrameThickness = new Thickness(-1), CaptionHeight = 0, ResizeBorderThickness = new Thickness(0), UseAeroCaptionButtons = false });
        // Windows only draws the backdrop on a framed window; the chrome above hides the frame, and
        // dropping the system menu stops it drawing its own caption buttons over the header.
        window.WindowStyle = WindowStyle.SingleBorderWindow;
        window.SourceInitialized += (_, _) =>
        {
            var handle = new WindowInteropHelper(window).Handle;
            _ = SetWindowLongPtr(handle, Style, GetWindowLongPtr(handle, Style) & ~SystemMenu);
            var source = HwndSource.FromHwnd(handle)!;
            source.CompositionTarget.BackgroundColor = Media.Colors.Transparent;
            // Windows turns acrylic solid once a window loses focus. The dashboard usually sits beside
            // the app in use, so tell the frame it is still active; keyboard focus is unaffected.
            source.AddHook((IntPtr hwnd, int message, IntPtr active, IntPtr detail, ref bool handled) =>
            {
                if (message != NonClientActivate || active != IntPtr.Zero) { return IntPtr.Zero; }
                handled = true;
                return DefWindowProc(hwnd, message, 1, -1);
            });
            Set(handle, DarkMode, 1);
            Set(handle, CornerPreference, Round);
            painted(Set(handle, BackdropType, Acrylic) == 0);
        };
    }

    private static int Set(IntPtr window, int attribute, int value) => DwmSetWindowAttribute(window, attribute, ref value, sizeof(int));

    private const int Style = -16, NonClientActivate = 0x86;

    [DllImport("user32.dll", EntryPoint = "DefWindowProcW")]
    private static extern IntPtr DefWindowProc(IntPtr window, int message, IntPtr wParam, IntPtr lParam);

    private const nint SystemMenu = 0x80000;

    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")]
    private static extern nint GetWindowLongPtr(IntPtr window, int index);

    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW")]
    private static extern nint SetWindowLongPtr(IntPtr window, int index, nint value);

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr window, int attribute, ref int value, int size);
}
