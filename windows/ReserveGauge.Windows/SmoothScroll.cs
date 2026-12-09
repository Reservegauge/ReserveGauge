using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;

namespace ReserveGauge.Windows;

/// <summary>
/// Eases wheel and touchpad scrolling toward its target instead of jumping a whole notch in one frame. Runs only
/// while moving, and jumps straight there when Windows animations are turned off.
/// </summary>
internal sealed class SmoothScroll
{
    /// <summary>Time for the remaining distance to shrink to about a third; short enough to feel direct.</summary>
    private const double Settle = 0.06;
    private readonly ScrollViewer viewer;
    private double target;
    private double placed = double.NaN;
    private TimeSpan last;
    private bool running;

    private SmoothScroll(ScrollViewer viewer)
    {
        this.viewer = viewer;
        viewer.PreviewMouseWheel += Wheel;
    }

    internal static void Attach(ScrollViewer viewer) => _ = new SmoothScroll(viewer);

    /// <summary>
    /// Where a wheel step leads. Steps add to the distance still to travel, so a quick flick of several notches
    /// goes as far as the notches ask rather than restarting from wherever the animation had reached.
    /// </summary>
    internal static double Next(double target, double current, bool moving, int delta, double lines, double extent)
    {
        var from = moving ? target : current;
        return Math.Clamp(from - delta / 120.0 * lines * 16, 0, Math.Max(0, extent));
    }

    /// <summary>One frame of exponential easing, the same speed at any refresh rate.</summary>
    internal static double Step(double current, double target, double seconds)
    {
        var next = current + (target - current) * (1 - Math.Exp(-seconds / Settle));
        return Math.Abs(target - next) < 1 ? target : next;
    }

    private void Wheel(object sender, MouseWheelEventArgs e)
    {
        // A wheel over something that scrolls itself (none today) still reaches it first.
        if (e.Handled || viewer.ScrollableHeight <= 0) { return; }
        e.Handled = true;
        // Someone else moved the view (a jump to the top, a kept offset after a redraw): start from there.
        var moving = running && Moved() < 1;
        var lines = SystemParameters.WheelScrollLines < 0 ? viewer.ViewportHeight / 16 : SystemParameters.WheelScrollLines;
        target = Next(target, viewer.VerticalOffset, moving, e.Delta, lines, viewer.ScrollableHeight);
        if (!SystemParameters.ClientAreaAnimation) { viewer.ScrollToVerticalOffset(target); return; }
        if (!moving) { Start(); }
    }

    private void Start()
    {
        if (running) { CompositionTarget.Rendering -= Frame; }
        running = true;
        last = TimeSpan.Zero;
        placed = viewer.VerticalOffset;
        CompositionTarget.Rendering += Frame;
    }

    private void Frame(object? sender, EventArgs e)
    {
        var now = ((RenderingEventArgs)e).RenderingTime;
        if (last == TimeSpan.Zero || now == last) { last = now; return; }
        var seconds = Math.Min((now - last).TotalSeconds, 0.05);
        last = now;
        // Stop if the view was moved another way or the dashboard closed.
        if (Moved() >= 1 || !viewer.IsVisible) { Stop(); return; }
        target = Math.Min(target, viewer.ScrollableHeight);
        placed = Step(placed, target, seconds);
        viewer.ScrollToVerticalOffset(placed);
        if (placed == target) { Stop(); }
    }

    /// <summary>How far the view is from where this last put it; a scroll offset can come back rounded.</summary>
    private double Moved() => Math.Abs(viewer.VerticalOffset - placed);

    private void Stop()
    {
        CompositionTarget.Rendering -= Frame;
        running = false;
    }
}
