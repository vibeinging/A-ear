import Foundation

/// Deletes audio that should no longer be kept. Rows, text and timings always stay.
public final class Housekeeper {
    public struct Cleanup: Equatable, Sendable {
        public var chunks: Int = 0
        public var bytes: Int64 = 0
        public var days: [String] = []

        public init() {}
    }

    private let store: Store
    private let clock: AearClock
    private let fileManager: FileManager

    public init(store: Store, clock: AearClock = SystemClock(), fileManager: FileManager = .default) {
        self.store = store
        self.clock = clock
        self.fileManager = fileManager
    }

    /// Deletes the audio of days the retention period has passed.
    public func expireAudio(policy: RetentionPolicy, today: String? = nil) throws -> Cleanup {
        let today = today ?? DayTime.dayKey(for: clock.now())
        guard let first = policy.firstKeptDay(today: today) else { return Cleanup() }
        let expired = try store.chunks(withAudio: .kept).filter { $0.day < first }
        return try discard(expired)
    }

    /// Deletes the oldest kept audio until `freeBytes()` reports at least `targetBytes`.
    /// Bounded, so a disk whose space does not come back cannot be emptied in one go, and
    /// recordings from the last `keepRecentMS` are never touched: low disk space is no reason
    /// to throw away the day's conversations.
    public func purgeOldest(
        freeBytes: () -> Int64?, targetBytes: Int64, keepRecentMS: Int64 = 86_400_000, limit: Int = 20
    ) throws -> Int {
        let cutoff = DayTime.milliseconds(of: clock.now()) - keepRecentMS
        var removed = 0
        for chunk in try store.chunks(withAudio: .kept) where chunk.endMS < cutoff {
            // Unknown free space is no reason to delete anything.
            guard let free = freeBytes(), free < targetBytes else { break }
            _ = try discard([chunk])
            removed += 1
            if removed >= limit { break }
        }
        return removed
    }

    /// Deletes the audio of these particular chunks, leaving the rows and their text.
    public func removeAudio(_ chunks: [ChunkRecord]) throws -> Cleanup {
        guard !chunks.isEmpty else { return Cleanup() }
        return try discard(chunks.filter { $0.audioState == .kept })
    }

    /// Trims excess diagnostic event logs and ancient expired 0-segment empty chunk rows.
    @discardableResult
    public func pruneMetadata(
        today: String? = nil,
        maxEvents: Int = 2_000,
        emptyChunkRetentionDays: Int = 90
    ) throws -> (eventsDeleted: Int, emptyChunksDeleted: Int) {
        let todayKey = today ?? DayTime.dayKey(for: clock.now())
        let cutoffDay: String
        if let ordinal = DayTime.dayOrdinal(todayKey), emptyChunkRetentionDays > 0 {
            cutoffDay = DayTime.day(fromOrdinal: ordinal - emptyChunkRetentionDays)
        } else {
            cutoffDay = ""
        }
        return try store.pruneHistoricalMetadata(maxEvents: maxEvents, emptyChunksBeforeDay: cutoffDay)
    }

    private func discard(_ chunks: [ChunkRecord]) throws -> Cleanup {
        var cleanup = Cleanup()
        try store.transaction {
            for chunk in chunks {
                // A file that is already gone is fine; the row still needs updating.
                try? fileManager.removeItem(at: chunk.fileURL)
                var record = chunk
                record.audioState = .expired
                try store.updateChunk(record)
                cleanup.chunks += 1
                cleanup.bytes += chunk.byteCount
                if !cleanup.days.contains(chunk.day) { cleanup.days.append(chunk.day) }
            }
        }
        return cleanup
    }
}
