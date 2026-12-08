import Foundation

/// Calendar days and clock strings. Every instant → local-time conversion goes through here,
/// so the rest of the app has one notion of "day" and tests can pin a zone.
public enum DayTime {
    public static let dayPattern = "yyyy-MM-dd"

    public static func nowMS() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    /// Milliseconds since the epoch for `date`.
    public static func milliseconds(of date: Date) -> Int64 {
        Int64(date.timeIntervalSince1970 * 1000)
    }

    public static func date(fromMS ms: Int64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
    }

    /// "2026-12-04" for the calendar day `date` falls on.
    public static func dayKey(for date: Date, timeZone: TimeZone = .current) -> String {
        let c = components([.year, .month, .day], of: date, in: timeZone)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    public static func dayKey(forMS ms: Int64, timeZone: TimeZone = .current) -> String {
        dayKey(for: date(fromMS: ms), timeZone: timeZone)
    }

    /// "14:30:05" for an instant.
    public static func clockString(forMS ms: Int64, timeZone: TimeZone = .current) -> String {
        let c = components([.hour, .minute, .second], of: date(fromMS: ms), in: timeZone)
        return String(format: "%02d:%02d:%02d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    /// "14:30:05" for an offset from the start of a recording; hours roll past 24.
    public static func clockString(forOffsetMS ms: Int64) -> String {
        let total = Int(ms / 1000)
        return String(format: "%02d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }

    /// "143005": chunk files are named after the second they start.
    public static func chunkFileStem(forMS ms: Int64, timeZone: TimeZone = .current) -> String {
        let c = components([.hour, .minute, .second], of: date(fromMS: ms), in: timeZone)
        return String(format: "%02d%02d%02d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    /// Start of a calendar day, written "2026-12-04", in `timeZone`.
    public static func dayStartMS(forDay day: String, timeZone: TimeZone = .current) -> Int64? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, (1...12).contains(parts[1]), (1...31).contains(parts[2]) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else { return nil }
        return Int64(date.timeIntervalSince1970 * 1000)
    }

    /// Days between 1970-01-01 and `day`. Calendar dates only — no zone is involved, so
    /// policies can compare and shift days without knowing where the Mac is.
    public static func dayOrdinal(_ day: String) -> Int? {
        guard let start = dayStartMS(forDay: day, timeZone: .gmt) else { return nil }
        return Int((start + 500) / 86_400_000)
    }

    /// The day `ordinal` days after 1970-01-01.
    public static func day(fromOrdinal ordinal: Int) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let date = Date(timeIntervalSince1970: TimeInterval(ordinal) * 86_400)
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// "1:02:03" for a duration.
    public static func durationString(ms: Int64) -> String {
        let total = Int(ms / 1000)
        return String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }

    private static func components(_ set: Set<Calendar.Component>, of date: Date, in timeZone: TimeZone) -> DateComponents {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.dateComponents(set, from: date)
    }
}
