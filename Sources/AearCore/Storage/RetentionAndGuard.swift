import Foundation

/// Space protection for the disk recordings are written to.
public struct DiskGuard: Equatable, Codable, Sendable {
    /// Below this the oldest recordings are deleted before their time.
    public var lowBytes: Int64
    /// Below this recording stops altogether.
    public var criticalBytes: Int64

    public init(lowBytes: Int64 = 5 * .gibibyte, criticalBytes: Int64 = .gibibyte) {
        self.lowBytes = max(0, lowBytes)
        self.criticalBytes = min(max(0, criticalBytes), self.lowBytes)
    }

    public enum Level: Equatable, Sendable {
        case ok
        case low
        case critical
    }

    /// An unknown amount of free space counts as fine; nothing can be done about it anyway.
    public func level(freeBytes: Int64?) -> Level {
        guard let freeBytes else { return .ok }
        if freeBytes < criticalBytes { return .critical }
        if freeBytes < lowBytes { return .low }
        return .ok
    }
}

/// How long recordings are kept. Text, timings and briefs are never deleted.
public struct RetentionPolicy: Equatable, Codable, Sendable {
    /// The choices offered in settings; nil keeps recordings forever.
    public static let presets: [Int?] = [7, 30, 90, nil]

    /// Days kept, counting today; nil keeps recordings forever.
    public var days: Int?

    public init(days: Int?) {
        self.days = days.map { max(1, $0) }
    }

    /// The oldest day still kept on `today`; nil when nothing ever expires.
    public func firstKeptDay(today: String) -> String? {
        guard let raw = days, raw > 0, let todayOrdinal = DayTime.dayOrdinal(today) else { return nil }
        return DayTime.day(fromOrdinal: todayOrdinal - raw + 1)
    }

    public func isExpired(day: String, today: String) -> Bool {
        guard let first = firstKeptDay(today: today) else { return false }
        // Day strings order chronologically as text.
        return day < first
    }

    public func label() -> String {
        guard let days, days > 0 else { return "永久" }
        return "\(days) 天"
    }
}
