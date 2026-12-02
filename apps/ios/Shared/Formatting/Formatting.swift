import Foundation

public enum Formatting {
    /// "now", "2m", "14m", "1h 5m", "3d": how long a row has been in its state.
    public static func elapsed(since start: Date, now: Date = .now) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        switch seconds {
        case ..<45: return "now"
        case ..<3600: return "\(max(1, (seconds + 30) / 60))m"
        case ..<86_400:
            let minutes = (seconds % 3600) / 60
            return minutes == 0 ? "\(seconds / 3600)h" : "\(seconds / 3600)h \(minutes)m"
        default: return "\(seconds / 86_400)d"
        }
    }

    /// "0.4s", "12s", "1m 12s": how long a step ran. Nil under a second unless `exact`.
    public static func duration(_ seconds: TimeInterval, exact: Bool = false) -> String? {
        guard seconds.isFinite, seconds >= 0 else { return nil }
        if seconds < 1 { return exact ? String(format: "%.1fs", seconds) : nil }
        if seconds < 60 { return "\(Int(seconds.rounded()))s" }
        let whole = Int(seconds.rounded())
        if whole < 3600 { return whole.isMultiple(of: 60) ? "\(whole / 60)m" : "\(whole / 60)m \(whole % 60)s" }
        return "\(whole / 3600)h \((whole % 3600) / 60)m"
    }

    /// "0:42", "12:05", "1:02:03": a call's length, as the Phone app counts it.
    public static func clock(_ seconds: TimeInterval) -> String {
        let whole = Duration.seconds(max(0, seconds.isFinite ? seconds.rounded(.down) : 0))
        return whole.formatted(.time(pattern: whole >= .seconds(3600) ? .hourMinuteSecond : .minuteSecond))
    }

    /// The same length for VoiceOver: "42 seconds", "12 minutes, 5 seconds".
    public static func spokenClock(_ seconds: TimeInterval) -> String {
        let whole = Duration.seconds(max(0, seconds.isFinite ? seconds.rounded(.down) : 0))
        return whole.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
    }

    /// "Updated 4m ago" ("Last seen 4m ago" with that `lead`), or nil while a reading is younger than `fresh`.
    public static func age(of date: Date, now: Date = .now, fresh: TimeInterval = 60, lead: String = "Updated") -> String? {
        let seconds = now.timeIntervalSince(date)
        guard seconds >= fresh else { return nil }
        let minutes = Int(seconds / 60)
        // The compact form every duration on the phone takes: "in 2h 14m", "4m ago".
        if minutes < 60 { return "\(lead) \(minutes)m ago" }
        if minutes < 24 * 60 { return "\(lead) \(minutes / 60)h ago" }
        return "\(lead) " + date.formatted(.dateTime.month(.abbreviated).day())
    }

    /// "82%", rounded the same way as the Mac.
    public static func percent(_ value: Double) -> String { "\(Int(value.rounded()))%" }

    /// A reset time the way rows show it: "2:14" today or within 12 hours, "Thu" within a week, "Oct 24" after. A reset
    /// two hours away past midnight is a time, not tomorrow's weekday.
    public static func reset(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) || date.timeIntervalSince(now) < 12 * 3600 {
            return date.formatted(.dateTime.hour(.defaultDigits(amPM: .omitted)).minute())
        }
        if date.timeIntervalSince(now) < 6 * 86_400 { return date.formatted(.dateTime.weekday(.abbreviated)) }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }

    /// "in 2h 14m" within a day, "Thu 8:54 PM" after: when a limit resets or an account is back.
    public static func until(_ date: Date, now: Date) -> String {
        let seconds = date.timeIntervalSince(now)
        guard seconds < 86_400 else { return date.formatted(.dateTime.weekday(.abbreviated).hour().minute()) }
        let minutes = max(1, Int((seconds / 60).rounded(.up)))
        return "in " + Self.minutes(minutes)
    }

    /// The same for VoiceOver: "in 2 hours, 14 minutes", "Thursday".
    public static func spokenUntil(_ date: Date, now: Date) -> String {
        let seconds = date.timeIntervalSince(now)
        guard seconds < 86_400 else { return date.formatted(.dateTime.weekday(.wide)) }
        let minutes = max(1, Int((seconds / 60).rounded(.up)))
        return "in " + Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .wide))
    }

    /// "9:12 PM" today, "Thu 9:12 PM" another day: when a reading was taken.
    public static func at(_ date: Date, now: Date) -> String {
        Calendar.current.isDate(date, inSameDayAs: now) ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }

    /// "40m", "1h 20m", "2h": the way every duration on Accounts is written.
    public static func minutes(_ minutes: Int) -> String {
        guard minutes >= 60 else { return "\(minutes)m" }
        return minutes.isMultiple(of: 60) ? "\(minutes / 60)h" : "\(minutes / 60)h \(minutes % 60)m"
    }

    public static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    public static func tokens(_ count: Int) -> String {
        count >= 1000 ? "\(count / 1000)k" : "\(count)"
    }

    /// "Quit ^[3 idle session](inflect: true)?" as "Quit 3 idle sessions?", for what is drawn as plain text: a dialog's
    /// title, a pill. Only `Text` inflects its own markup; a dialog's title and `String(localized:)` show it as written.
    public static func inflected(_ value: String.LocalizationValue) -> String {
        String(AttributedString(localized: value).characters)
    }

    /// "Yesterday at 3:06 PM", "Today at 9:12 AM", "Oct 12 at 4:40 PM".
    public static func separator(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDateInToday(date) { return "Today at \(time)" }
        if calendar.isDateInYesterday(date) { return "Yesterday at \(time)" }
        return date.formatted(.dateTime.month(.abbreviated).day()) + " at \(time)"
    }
}
