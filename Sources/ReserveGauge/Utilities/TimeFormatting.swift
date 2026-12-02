import Foundation

enum TimeFormatting {
    /// Multi-day charts need calendar dates so equal weekday/time pairs in
    /// different weeks are distinguishable. Keep intraday charts compact.
    static func chartTime(_ date: Date, span: TimeInterval) -> String {
        guard span >= 86400 else { return clock(date) }
        return (span >= 365 * 86400 ? chartYearTime : chartDayTime).string(from: date)
    }

    private static let chartDayTime: DateFormatter = {
        let format = DateFormatter(); format.locale = .autoupdatingCurrent
        format.setLocalizedDateFormatFromTemplate("d MMM HH:mm")
        return format
    }()
    private static let chartYearTime: DateFormatter = {
        let format = DateFormatter(); format.locale = .autoupdatingCurrent
        format.setLocalizedDateFormatFromTemplate("d MMM yyyy HH:mm")
        return format
    }()

    /// Compact countdown like "3h 20m", "48m", "<1m", "—".
    static func countdown(_ interval: TimeInterval?) -> String {
        guard let interval, interval.isFinite else { return "—" }
        if interval <= 0 { return "now" }
        let total = Int(interval.rounded())
        let days = total / 86_400
        let hours = (total % 86_400) / 3600
        let mins = (total % 3600) / 60
        if days >= 1 {
            return hours > 0 ? "\(days)d \(hours)h" : "\(days)d"
        }
        if hours >= 1 {
            return mins > 0 ? "\(hours)h \(mins)m" : "\(hours)h"
        }
        if mins >= 1 { return "\(mins)m" }
        return "<1m"
    }

    /// Longer "in 3h 20m" form, or "now"/"—".
    static func relativeCountdown(_ interval: TimeInterval?) -> String {
        guard let interval, interval.isFinite, interval > 0 else {
            if let interval, interval <= 0 { return "now" }
            return "—"
        }
        return "in " + countdown(interval)
    }

    /// "resets at 14:32" style clock for a reset date.
    static func clock(_ date: Date?) -> String {
        guard let date else { return "—" }
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }

    /// Clock that adds the day whenever the date isn't today, so a future
    /// "Runs out" time can't be misread as later today. "22:59" today;
    /// "Mon 22:59" within a week; "Mon 12 Jun 22:59" further out.
    static func clockWithDay(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "—" }
        let time = clock(date)
        let cal = Calendar.current
        if cal.isDateInToday(date) { return time }
        let wf = DateFormatter(); wf.locale = .autoupdatingCurrent
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: now),
                                      to: cal.startOfDay(for: date)).day ?? 0
        if days < 7 {
            wf.dateFormat = "EEE"                        // Mon
        } else {
            wf.setLocalizedDateFormatFromTemplate("EEE d MMM")   // Mon 12 Jun
        }
        return "\(wf.string(from: date)) \(time)"
    }

    /// "12 Jul" — short day + month, locale-aware. For expiry dates.
    static func dayMonth(_ date: Date) -> String {
        let f = DateFormatter(); f.locale = .autoupdatingCurrent
        f.setLocalizedDateFormatFromTemplate("d MMM")
        return f.string(from: date)
    }

    private static let resetTime: DateFormatter = {
        let f = DateFormatter(); f.locale = .autoupdatingCurrent
        f.setLocalizedDateFormatFromTemplate("HH:mm")   // 24h or 12h per locale
        return f
    }()

    /// Human reset phrase: "resets 21:00 today", "…tomorrow", "…Wed", or
    /// "…Wed 12 Jun" if further out. Returns nil for missing/past dates.
    static func resetPhrase(_ date: Date?, now: Date = Date()) -> String? {
        guard let date, date > now else { return nil }
        let cal = Calendar.current
        let time = resetTime.string(from: date)
        if cal.isDateInToday(date) { return "resets \(time) today" }
        if cal.isDateInTomorrow(date) { return "resets \(time) tomorrow" }
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: now),
                                      to: cal.startOfDay(for: date)).day ?? 0
        let wf = DateFormatter(); wf.locale = .autoupdatingCurrent
        if days < 7 {
            wf.dateFormat = "EEE"                        // Wed
            return "resets \(wf.string(from: date)) \(time)"
        }
        wf.setLocalizedDateFormatFromTemplate("EEE d MMM")   // Wed 12 Jun
        return "resets \(wf.string(from: date)) \(time)"
    }
}
