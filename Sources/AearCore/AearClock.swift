import Foundation

/// Time source, injectable so retention and grouping logic can be tested against fixed dates.
public protocol AearClock: Sendable {
    func now() -> Date
}

public struct SystemClock: AearClock {
    public init() {}

    public func now() -> Date { Date() }
}

/// A clock that never moves.
public struct FixedClock: AearClock {
    public let instant: Date

    public init(_ instant: Date) {
        self.instant = instant
    }

    public func now() -> Date { instant }
}
