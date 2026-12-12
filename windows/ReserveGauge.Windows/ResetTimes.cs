using System.Globalization;

namespace ReserveGauge.Windows;

/// <summary>Reset and expiry times in local time, worded as the Mac's TimeFormatting. The clock follows the Windows
/// locale (12 or 24-hour) and day and month names follow its language.</summary>
internal static class ResetTimes
{
    /// <summary>"21:00 today", "21:00 tomorrow", "Wed 21:00" within the next 7 days, "Wed 12 Jun 21:00" beyond.</summary>
    internal static string When(DateTimeOffset at, DateTimeOffset now, TimeZoneInfo? zone = null, CultureInfo? culture = null)
    {
        culture ??= CultureInfo.CurrentCulture;
        var (local, days) = Local(at, now, zone);
        var time = Time(local, culture);
        return days switch
        {
            0 => $"{time} today",
            1 => $"{time} tomorrow",
            > 1 and < 7 => $"{local.ToString("ddd", culture)} {time}",
            _ => $"{local.ToString("ddd d MMM", culture)} {time}",
        };
    }

    /// <summary>The Mac's clockWithDay, for run-out times: a time today, a weekday within the week, a date beyond.</summary>
    internal static string Clock(DateTimeOffset at, DateTimeOffset now, TimeZoneInfo? zone = null, CultureInfo? culture = null)
    {
        culture ??= CultureInfo.CurrentCulture;
        var (local, days) = Local(at, now, zone);
        var time = Time(local, culture);
        return days == 0 ? time : days is > 0 and < 7 ? $"{local.ToString("ddd", culture)} {time}" : $"{local.ToString("ddd d MMM", culture)} {time}";
    }

    /// <summary>"12 Jul 14:30": a saved reset's expiry.</summary>
    internal static string Expiry(DateTimeOffset at, TimeZoneInfo? zone = null, CultureInfo? culture = null)
    {
        culture ??= CultureInfo.CurrentCulture;
        var local = TimeZoneInfo.ConvertTime(Nearest(at), zone ?? TimeZoneInfo.Local).DateTime;
        return $"{local.ToString("d MMM", culture)} {Time(local, culture)}";
    }

    /// <summary>The locale's short time without seconds: "21:00" in en-GB, "9:00 PM" in en-US.</summary>
    private static string Time(DateTime local, CultureInfo culture) => local.ToString(culture.DateTimeFormat.ShortTimePattern, culture);

    /// <summary>The local time and how many calendar days ahead of today it falls.</summary>
    private static (DateTime Local, int Days) Local(DateTimeOffset at, DateTimeOffset now, TimeZoneInfo? zone)
    {
        zone ??= TimeZoneInfo.Local;
        var local = TimeZoneInfo.ConvertTime(Nearest(at), zone).DateTime;
        var today = TimeZoneInfo.ConvertTime(now, zone).DateTime.Date;
        return (local, (int)(local.Date - today).TotalDays);
    }

    /// <summary>Cut to the minute, as the providers' own pages show it, except a time within a second of the next
    /// minute: Claude reports one reset as 00:59:59.8 and then 01:00:00.4, which would otherwise flip between two times.</summary>
    private static DateTimeOffset Nearest(DateTimeOffset at) =>
        new((at.Ticks + TimeSpan.TicksPerSecond) / TimeSpan.TicksPerMinute * TimeSpan.TicksPerMinute, at.Offset);

    /// <summary>An ISO 8601 time such as "2026-07-12T02:09:32.344458Z", with any number of decimal places. Null when unreadable.</summary>
    internal static DateTimeOffset? ParseIso(string? text) =>
        DateTimeOffset.TryParse(text, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out var at) ? at : null;
}
