import Foundation
import ThreeCore

/// Every way the app turns a time, a length or a day into words, so each reads the same on every surface.
enum Format {
    /// "45:00", "1:05:00", or "+04:12" once overrun.
    static func clock(_ seconds: TimeInterval) -> String {
        let over = seconds < 0
        let s = Int(abs(seconds).rounded(over ? .up : .down))
        let body = s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
            : String(format: "%02d:%02d", s / 60, s % 60)
        return over ? "+" + body : body
    }

    /// "1h 20m", "45m", "0m".
    static func duration(_ seconds: TimeInterval) -> String {
        let m = Int(seconds / 60)
        if m >= 60 { return m % 60 == 0 ? "\(m / 60)h" : "\(m / 60)h \(m % 60)m" }
        return "\(m)m"
    }

    /// "Today", "Tomorrow", "Wednesday" within the week, else "Mon 16 Nov".
    static func dayName(_ day: DayKey, today: DayKey) -> String {
        let days = Calendar.current.dateComponents([.day], from: today.startDate, to: day.startDate).day ?? 0
        switch days {
        case 0: return "Today"
        case 1: return "Tomorrow"
        case -1: return "Yesterday"
        case 2..<7: return day.startDate.formatted(.dateTime.weekday(.wide))
        default: return day.startDate.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
        }
    }

    static func time(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }

    /// "3:45 PM" later today, else "Sat 2:00 AM", so an end on another day never reads as today.
    static func until(_ date: Date, now: Date) -> String {
        Calendar.current.isDate(date, inSameDayAs: now) ? time(date) : date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }

    /// "4:35 → 5:20 PM", dropping the first period when both share it.
    static func span(_ start: Date, _ end: Date) -> String {
        let a = time(start), b = time(end)
        let suffixes = [" AM", " PM", "\u{202F}AM", "\u{202F}PM"]
        if let s = suffixes.first(where: { a.hasSuffix($0) && b.hasSuffix($0) }) {
            return "\(a.dropLast(s.count)) → \(b)"
        }
        return "\(a) → \(b)"
    }

    /// "Mon 2", or "Monday November 2 2026" in full, in the Mac's language. A day key is a calendar date, so it is
    /// parsed in UTC to stay on the same date anywhere.
    static func historyDay(_ day: DayKey, full: Bool = false) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        let date = formatter.date(from: day.rawValue)!
        formatter.locale = .current
        formatter.setLocalizedDateFormatFromTemplate(full ? "EEEE MMMM d yyyy" : "EEE d")
        return formatter.string(from: date)
    }
}
