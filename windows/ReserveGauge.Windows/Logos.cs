using System.Windows;
using System.Windows.Controls;
using System.Windows.Media.Animation;
using Media = System.Windows.Media;

namespace ReserveGauge.Windows;

/// <summary>Each provider's own mark, all drawn to the same square so the readings beside or beneath them line
/// up. The shapes are their owners' trademarks, used only to say whose quota is shown.</summary>
internal static class Logos
{
    internal const double Size = 14;

    internal static FrameworkElement For(string provider, bool light)
    {
        var ink = Theme.Brush(light ? "1A1A1A" : "FFFFFF");
        return provider switch
        {
            "codex" => Mark(OpenAI, ink),
            "claude" => Mark(Claude, Theme.Brush("D97757")),
            "grok" => Mark(Grok, ink),
            "gemini" => Mark(Gemini, new Media.LinearGradientBrush(
                new Media.GradientStopCollection { new(Media.Color.FromRgb(0x42, 0x85, 0xF4), 0), new(Media.Color.FromRgb(0x9B, 0x72, 0xCB), 0.6), new(Media.Color.FromRgb(0xD9, 0x65, 0x70), 1) },
                new System.Windows.Point(0, 1), new System.Windows.Point(1, 0))),
            _ => throw new ArgumentOutOfRangeException(nameof(provider), provider, "No mark for this provider."),
        };
    }

    /// <summary>A provider's mark in one colour, for states drawn in a tint rather than the owner's artwork.</summary>
    internal static FrameworkElement For(string provider, Media.Brush fill) => Mark(provider switch
    {
        "codex" => OpenAI,
        "claude" => Claude,
        "grok" => Grok,
        "gemini" => Gemini,
        _ => throw new ArgumentOutOfRangeException(nameof(provider), provider, "No mark for this provider."),
    }, fill);

    /// <summary>A mark as the Mac's menu bar draws it (MenuBarLogoTide): neutral while idle; while agents work, in the
    /// provider's active colour, as a band of full ink rising through half-strength ink. With Windows animations off
    /// the working mark is solid ink instead.</summary>
    internal static FrameworkElement Strip(string provider, bool light, bool working, bool animated)
    {
        var neutral = light ? Media.Color.FromRgb(0x1A, 0x1A, 0x1A) : Media.Colors.White;
        if (!working) { return For(provider, Solid(neutral)); }
        var ink = ActiveColour(provider, light);
        if (!animated) { return For(provider, Solid(ink)); }
        var half = Media.Color.FromRgb((byte)((ink.R + neutral.R) / 2), (byte)((ink.G + neutral.G) / 2), (byte)((ink.B + neutral.B) / 2));
        // From the bottom of the band to its top, faded at both ends, 1.6 marks tall, as the Mac's tide layer.
        var band = new Media.LinearGradientBrush { StartPoint = new System.Windows.Point(0.5, 1), EndPoint = new System.Windows.Point(0.5, 0) };
        band.GradientStops.Add(new Media.GradientStop(Media.Color.FromArgb(0, ink.R, ink.G, ink.B), 0));
        band.GradientStops.Add(new Media.GradientStop(ink, 0.31));
        band.GradientStops.Add(new Media.GradientStop(ink, 0.80));
        band.GradientStops.Add(new Media.GradientStop(Media.Color.FromArgb(0, ink.R, ink.G, ink.B), 1));
        band.RelativeTransform = new Media.TransformGroup { Children = { new Media.ScaleTransform(1, 1.6), Tide } };
        var mark = new Grid { Width = Size, Height = Size };
        mark.Children.Add(For(provider, Solid(half)));
        mark.Children.Add(For(provider, band));
        return mark;
    }

    /// <summary>The Mac's activeColour: brand colours tuned to read on a dark or a light bar.</summary>
    private static Media.Color ActiveColour(string provider, bool light) => (Media.Color)Media.ColorConverter.ConvertFromString((provider, light) switch
    {
        ("codex", false) => "#57BFFF",
        ("codex", true) => "#336BBD",
        ("claude", false) => "#FF9E78",
        ("claude", true) => "#A34024",
        ("gemini", _) => "#9C73CC",
        (_, false) => "#C9C9C9",
        _ => "#3B3B3B",
    })!;

    private static Media.SolidColorBrush Solid(Media.Color colour)
    {
        var brush = new Media.SolidColorBrush(colour);
        brush.Freeze();
        return brush;
    }

    /// <summary>Where the band sits, as a share of the mark's height from its top. Every working mark shares this one
    /// transform, so a single clock drives them all and none is left ticking when the strip is redrawn.</summary>
    private static readonly Media.TranslateTransform Tide = new(0, 1);
    private static bool tideRunning;

    /// <summary>Runs the rise while any mark shows it and stops it otherwise. The Mac's keyframes: the band climbs from
    /// below the mark (easing out), crosses it, then leaves through the top (easing in), every 3.2 seconds.</summary>
    internal static void RunTide(bool run)
    {
        if (run == tideRunning) { return; }
        tideRunning = run;
        if (!run) { Tide.BeginAnimation(Media.TranslateTransform.YProperty, null); return; }
        var rise = new DoubleAnimationUsingKeyFrames { Duration = TimeSpan.FromSeconds(3.2), RepeatBehavior = RepeatBehavior.Forever };
        rise.KeyFrames.Add(new LinearDoubleKeyFrame(1.0, KeyTime.FromTimeSpan(TimeSpan.Zero)));
        rise.KeyFrames.Add(new SplineDoubleKeyFrame(0.03, KeyTime.FromPercent(0.44), new KeySpline(0, 0, 0.58, 1)));
        rise.KeyFrames.Add(new LinearDoubleKeyFrame(-0.24, KeyTime.FromPercent(0.62)));
        rise.KeyFrames.Add(new SplineDoubleKeyFrame(-1.6, KeyTime.FromPercent(1), new KeySpline(0.42, 0, 1, 1)));
        // 15 frames a second keeps the rise smooth on a 14-pixel mark; more only costs processor time and battery.
        Timeline.SetDesiredFrameRate(rise, 15);
        Tide.BeginAnimation(Media.TranslateTransform.YProperty, rise);
    }

    /// <summary>Any shape, scaled to fill the square and centred in it.</summary>
    internal static FrameworkElement Mark(string path, Media.Brush fill) => new Border
    {
        Width = Size,
        Height = Size,
        Child = new System.Windows.Shapes.Path
        {
            // F1 is the non-zero fill rule SVG artwork assumes.
            Data = Media.Geometry.Parse("F1 " + path),
            Fill = fill,
            Stretch = Media.Stretch.Uniform,
            HorizontalAlignment = System.Windows.HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
        },
    };

    private const string OpenAI = "M32.8377 17.282C33.2127 16.25 33.3072 15.218 33.2127 14.1875C33.1197 13.1571 32.7447 12.1251 32.2752 11.1876C31.4322 9.78209 30.2127 8.6571 28.8072 8.0001C27.3072 7.34461 25.7127 7.15711 24.1197 7.53211C23.3698 6.78212 22.5253 6.12512 21.5878 5.65713C20.6503 5.18913 19.5253 5.00013 18.4948 5.00013C16.8851 4.99074 15.3125 5.48246 13.9948 6.40712C12.6824 7.34311 11.7449 8.6571 11.2754 10.1571C10.1504 10.4376 9.21289 10.9071 8.27539 11.4696C7.4324 12.1251 6.77541 12.9696 6.21291 13.8126C5.36992 15.2195 5.08792 16.8125 5.27542 18.407C5.46399 19.9968 6.11605 21.496 7.1504 22.718C6.79608 23.7086 6.66795 24.7659 6.77541 25.8124C6.86991 26.8444 7.2449 27.8749 7.7129 28.8124C8.55739 30.2194 9.77538 31.3444 11.1824 31.9999C12.6824 32.6569 14.2753 32.8444 15.8698 32.4694C16.6198 33.2194 17.4628 33.8749 18.4003 34.3444C19.3378 34.8139 20.4628 34.9999 21.4948 34.9999C23.1043 35.0097 24.6769 34.5185 25.9947 33.5944C27.3072 32.6569 28.2447 31.3444 28.7127 29.8444C29.7719 29.6432 30.7682 29.1934 31.6197 28.5319C32.4627 27.8749 33.2127 27.1249 33.6822 26.1874C34.5251 24.7819 34.8071 23.1875 34.6196 21.5945C34.4322 20 33.8697 18.5015 32.8377 17.282ZM21.5878 33.0304C20.0878 33.0304 18.9628 32.5609 17.9323 31.7179C17.9323 31.7179 18.0253 31.6234 18.1198 31.6234L24.1197 28.1554C24.2862 28.0803 24.4196 27.9469 24.4947 27.7804C24.5698 27.636 24.6021 27.4731 24.5877 27.3109V18.875L27.1197 20.375V27.3124C27.1455 28.0547 27.0215 28.7945 26.755 29.4878C26.4885 30.181 26.085 30.8134 25.5687 31.3473C25.0523 31.8811 24.4337 32.3054 23.7497 32.5949C23.0658 32.8843 22.3305 33.0314 21.5878 33.0304ZM9.49488 27.8749C8.83789 26.7499 8.55739 25.4374 8.83789 24.125C8.83789 24.125 8.93239 24.2195 9.02539 24.2195L15.0253 27.6874C15.1693 27.7638 15.3325 27.7966 15.4948 27.7819C15.6823 27.7819 15.8698 27.7819 15.9628 27.6874L23.2753 23.4695V26.3749L17.1823 29.9374C16.5506 30.3042 15.8527 30.5427 15.1287 30.6393C14.4046 30.7358 13.6686 30.6884 12.9629 30.4999C11.4629 30.1249 10.2449 29.1874 9.49488 27.8749ZM7.9004 14.8445C8.56239 13.7234 9.58826 12.8627 10.8074 12.4056V19.532C10.8074 19.718 10.8074 19.907 10.9004 20C10.9755 20.1665 11.1089 20.2998 11.2754 20.375L18.5878 24.5944L16.0573 26.0944L10.0574 22.625C9.41842 22.2639 8.85742 21.7797 8.40684 21.2004C7.95627 20.6211 7.62506 19.9582 7.4324 19.25C7.05741 17.8445 7.1504 16.157 7.9004 14.8445ZM28.6197 19.625L21.3073 15.407L23.8377 13.9071L29.8377 17.375C30.7752 17.9375 31.5252 18.6875 31.9947 19.625C32.4642 20.5625 32.7447 21.5945 32.6502 22.7195C32.5603 23.7755 32.1699 24.7837 31.5252 25.6249C30.8697 26.4694 30.0252 27.1249 28.9947 27.4999V20.375C28.9947 20.1875 28.9947 20 28.9002 19.907C28.9002 19.907 28.8072 19.718 28.6197 19.625ZM31.1502 15.875C31.1502 15.875 31.0572 15.782 30.9627 15.782L24.9627 12.3126C24.7752 12.2196 24.6822 12.2196 24.4947 12.2196C24.3072 12.2196 24.1197 12.2196 24.0252 12.3126L16.7128 16.532V13.6251L22.8073 10.0626C23.7448 9.50009 24.7752 9.31259 25.9002 9.31259C26.9322 9.31259 27.9627 9.68759 28.9002 10.3446C29.7447 11.0001 30.4947 11.8446 30.8697 12.7821C31.2447 13.7196 31.3377 14.8445 31.1502 15.875ZM15.4003 21.125L12.8699 19.625V12.5946C12.8699 11.5626 13.1503 10.4376 13.7128 9.59459C14.2753 8.6571 15.1198 8.0001 16.0573 7.53211C17.0127 7.05249 18.0956 6.88812 19.1503 7.06261C20.1823 7.15711 21.2128 7.62511 22.0573 8.2821C22.0573 8.2821 21.9628 8.3751 21.8698 8.3751L15.8698 11.8446C15.7033 11.9197 15.57 12.0531 15.4948 12.2196C15.4003 12.4071 15.4003 12.5001 15.4003 12.6876V21.125ZM16.7128 18.125L19.9948 16.25L23.2753 18.125V21.875L19.9948 23.75L16.7128 21.875V18.125Z";

    private const string Claude = "M11.376 24L10.776 23.544l-.336-.744.336-1.488.384-1.92.312-1.536.288-1.896.168-.624-.024-.048-.12.024-1.44 1.968-2.184 2.952-1.728 1.824-.408.168-.72-.36.072-.672.408-.576 2.376-3.048 1.44-1.896.936-1.08-.024-.144h-.048l-6.336 4.128-1.128.144-.504-.456.072-.744.24-.24 1.896-1.32 4.728-2.64.072-.24-.072-.12h-.24l-.792-.048-2.688-.072-2.328-.096-2.28-.12-.576-.12-.528-.72.048-.36.48-.312.696.048 1.512.12 2.28.144 1.656.096 2.448.264h.384l.048-.168-.12-.096-.096-.096-2.376-1.584-2.544-1.68-1.344-.984-.72-.504-.36-.456-.144-1.008.648-.72.888.072.216.048.888.696 1.896 1.464 2.496 1.848.36.288.168-.096v-.072l-.168-.264-1.344-2.448-1.44-2.496-.648-1.032-.168-.624c-.064-.216-.096-.456-.096-.72l.744-1.008.408-.144 1.008.144.408.36.624 1.416.984 2.232 1.56 3.024.456.912.24.816.096.264h.168v-.144l.12-1.728.24-2.088.24-2.688.072-.768.384-.912.744-.48.576.264.48.696-.072.432-.264 1.848-.576 2.904-.36 1.968h.216l.24-.264.984-1.296 1.656-2.064.72-.816.864-.912.552-.432h1.032l.744 1.128-.336 1.176-1.056 1.344-.888 1.128-1.272 1.704-.768 1.368.072.096h.168l2.856-.624 1.56-.264 1.824-.312.84.384.096.384-.336.816-1.968.48-2.304.456-3.432.816-.048.024.048.072 1.536.144.672.048h1.632l3.024.216.792.528.456.624-.072.504-1.224.6-1.632-.384-3.84-.912-1.296-.312h-.192v.096l1.104 1.08 1.992 1.8 2.52 2.328.12.576-.312.48-.336-.048-2.208-1.68-.864-.744-1.92-1.608h-.12v.168l.432.648 2.352 3.528.12 1.08-.168.336-.624.216-.648-.12-1.392-1.92-1.416-2.184-1.152-1.944-.12.096-.696 7.248-.312.36-.72.288Z";

    private const string Grok = "M9.26905 15.284L17.2479 9.36086C17.6391 9.07047 18.1981 9.18374 18.3845 9.63478C19.3655 12.0135 18.9272 14.8721 16.9755 16.8349C15.0238 18.7976 12.3082 19.228 9.8261 18.2477L7.1146 19.5102C11.0037 22.1834 15.7263 21.5223 18.6774 18.5525C21.0182 16.1985 21.7432 12.9897 21.0653 10.0961L21.0714 10.1023C20.0884 5.85143 21.3131 4.15233 23.8218 0.677913C23.8812 0.595532 23.9406 0.513151 24 0.428711L20.6987 3.74866V3.73836L9.267 15.2861 M7.62249 16.7237C4.83113 14.0422 5.3124 9.89222 7.69417 7.49905C9.45541 5.72786 12.341 5.00497 14.86 6.06768L17.5653 4.81138C17.0779 4.45714 16.4533 4.07613 15.7365 3.80839C12.4966 2.46764 8.6178 3.13492 5.98413 5.78141C3.45081 8.32904 2.65415 12.2463 4.02219 15.5889C5.04412 18.0871 3.36889 19.8541 1.68137 21.6377C1.08337 22.2699 0.483318 22.9022 0 23.5716L7.62045 16.7257";

    private const string Gemini = "M57.0667 28.6103C52.1359 26.4878 47.8217 23.576 44.1223 19.8784C40.4247 16.1808 37.5128 11.8649 35.3902 6.9342C34.5754 5.04449 33.9206 3.10204 33.4186 1.11049C33.2549 0.459368 32.6711 0.0010376 32 0.0010376C31.3288 0.0010376 30.745 0.459368 30.5813 1.11049C30.0793 3.10204 29.4246 5.04267 28.6097 6.9342C26.4872 11.8649 23.5753 16.1808 19.8777 19.8784C16.18 23.576 11.864 26.4878 6.93327 28.6103C5.04353 29.4251 3.10105 30.0799 1.10947 30.5819C0.458338 30.7456 0 31.3294 0 32.0005C0 32.6716 0.458338 33.2555 1.10947 33.4191C3.10105 33.9211 5.04172 34.5759 6.93327 35.3907C11.864 37.5132 16.1782 40.4251 19.8777 44.1226C23.5771 47.8202 26.4872 52.1361 28.6097 57.0668C29.4246 58.9565 30.0793 60.899 30.5813 62.8905C30.745 63.5416 31.3288 64 32 64C32.6711 64 33.2549 63.5416 33.4186 62.8905C33.9206 60.899 34.5754 58.9583 35.3902 57.0668C37.5128 52.1361 40.4247 47.822 44.1223 44.1226C47.8199 40.4251 52.1359 37.5132 57.0667 35.3907C58.9564 34.5759 60.8989 33.9211 62.8905 33.4191C63.5416 33.2555 64 32.6716 64 32.0005C64 31.3294 63.5416 30.7456 62.8905 30.5819C60.8989 30.0799 58.9582 29.4251 57.0667 28.6103Z";
}
