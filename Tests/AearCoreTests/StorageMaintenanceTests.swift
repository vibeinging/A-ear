import XCTest
@testable import AearCore

final class StagingMoverTests: AearTestCase {
    private var external: URL { scratch.appendingPathComponent("External", isDirectory: true) }
    private var staged: URL { StorageLayout.dayDirectory(root: StorageLayout.stagingDirectory, day: "2026-12-04").appendingPathComponent("143005.caf") }
    private var target: URL { StorageLayout.dayDirectory(root: external, day: "2026-12-04").appendingPathComponent("143005.caf") }

    private func insert(_ url: URL, byteCount: Int? = nil, into store: Store) throws -> ChunkRecord {
        var record = chunkRecord(url, byteCount: byteCount)
        try store.insertChunk(&record)
        return record
    }

    func testStagedChunksMoveToTheRecordingsLocation() throws {
        let store = try Store(url: storeURL)
        try writeFile(staged, bytes: 300)
        let record = try insert(staged, into: store)
        // A chunk that was on the location all along must not be touched.
        let settled = try insert(writeFile(StorageLayout.dayDirectory(root: external, day: "2026-12-03").appendingPathComponent("090000.caf"), bytes: 50), into: store)

        let outcome = StagingMover.moveStaged(store: store, to: external)
        XCTAssertEqual(outcome.failed, [])
        XCTAssertEqual(outcome.moved.map(\.id), [record.id])
        let moved = outcome.moved[0]
        XCTAssertEqual(moved.filePath, target.path)
        XCTAssertEqual(moved.audioState, .kept)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
        XCTAssertEqual(try store.chunk(id: record.id), moved)
        XCTAssertNil(try store.chunk(atPath: staged.path))
        XCTAssertEqual(try store.chunk(id: settled.id)?.filePath, settled.filePath)

        // Nothing staged any more: a second pass is a no-op.
        let again = StagingMover.moveStaged(store: store, to: external)
        XCTAssertTrue(again.moved.isEmpty)
        XCTAssertTrue(again.failed.isEmpty)
    }

    func testSizeMismatchLeavesTheStagedFileAndTheRowAlone() throws {
        let store = try Store(url: storeURL)
        try writeFile(staged, bytes: 300)
        let record = try insert(staged, byteCount: 999, into: store)

        let outcome = StagingMover.moveStaged(store: store, to: external)
        XCTAssertTrue(outcome.moved.isEmpty)
        XCTAssertEqual(outcome.failed.map(\.chunk.id), [record.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertEqual(try store.chunk(id: record.id), record)
    }

    func testNameCollisionGetsASuffix() throws {
        let store = try Store(url: storeURL)
        try writeFile(staged, bytes: 300)
        let record = try insert(staged, into: store)
        try writeFile(target, bytes: 1)

        let outcome = StagingMover.moveStaged(store: store, to: external)
        XCTAssertEqual(outcome.failed, [])
        let renamed = target.deletingLastPathComponent().appendingPathComponent("143005-2.caf")
        XCTAssertEqual(outcome.moved.map(\.filePath), [renamed.path])
        XCTAssertEqual(try store.chunk(id: record.id)?.filePath, renamed.path)
        XCTAssertEqual(fileSize(target), 1)
        XCTAssertEqual(fileSize(renamed), 300)
    }

    private func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? -1
    }
}

/// Free space as a purge sees it, reading after reading.
final class FreeSpace: @unchecked Sendable {
    private let readings: [Int64]
    private(set) var calls = 0

    init(_ readings: [Int64]) {
        self.readings = readings
    }

    func next() -> Int64? {
        defer { calls += 1 }
        return readings[min(calls, readings.count - 1)]
    }
}

final class HousekeeperTests: AearTestCase {
    private var root: URL { scratch.appendingPathComponent("Recordings", isDirectory: true) }

    @discardableResult
    private func insert(_ day: String, _ time: String, into store: Store) throws -> ChunkRecord {
        var record = chunkRecord(try writeFile(StorageLayout.dayDirectory(root: root, day: day).appendingPathComponent("\(time).caf"), bytes: 100))
        try store.insertChunk(&record)
        return record
    }

    func testRetentionDeletesOldAudioAndKeepsTheRows() throws {
        let store = try Store(url: storeURL)
        let old = try insert("2026-11-04", "143005", into: store)
        let recent = try insert("2026-11-05", "143005", into: store)
        let housekeeper = Housekeeper(store: store, clock: FixedClock(noon(on: "2026-12-04")))

        let cleanup = try housekeeper.expireAudio(policy: RetentionPolicy(days: 30))
        XCTAssertEqual(cleanup.chunks, 1)
        XCTAssertEqual(cleanup.bytes, 100)
        XCTAssertEqual(cleanup.days, ["2026-11-04"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.filePath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recent.filePath))

        let kept = try XCTUnwrap(store.chunk(id: old.id))
        XCTAssertEqual(kept.audioState, .expired)
        XCTAssertEqual(kept.durationMS, old.durationMS, "timings stay with the text")
        XCTAssertEqual(try store.recordedMS(onDay: "2026-11-04"), 300_000)
        XCTAssertEqual(try store.chunks(withAudio: .kept).map(\.id), [recent.id])

        // The text of the expired day is not deleted a second time.
        XCTAssertEqual(try housekeeper.expireAudio(policy: RetentionPolicy(days: 30)).chunks, 0)
    }

    func testForeverKeepsEverything() throws {
        let store = try Store(url: storeURL)
        let old = try insert("2020-01-01", "143005", into: store)
        let housekeeper = Housekeeper(store: store, clock: FixedClock(noon(on: "2026-12-04")))

        XCTAssertEqual(try housekeeper.expireAudio(policy: RetentionPolicy(days: nil)).chunks, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.filePath))
    }

    func testPurgeDeletesOldestUntilThereIsRoom() throws {
        let store = try Store(url: storeURL)
        let oldest = try insert("2026-12-01", "090000", into: store)
        let middle = try insert("2026-12-02", "090000", into: store)
        let newest = try insert("2026-12-03", "090000", into: store)
        let free = FreeSpace([1, 1, 10_000])
        let housekeeper = Housekeeper(store: store, clock: FixedClock(noon(on: "2026-12-04")))

        XCTAssertEqual(try housekeeper.purgeOldest(freeBytes: free.next, targetBytes: 5_000), 2)
        XCTAssertEqual(try store.chunks(withAudio: .kept).map(\.id), [newest.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldest.filePath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: middle.filePath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: newest.filePath))
    }

    func testPurgeIsBoundedWhenSpaceDoesNotComeBack() throws {
        let store = try Store(url: storeURL)
        for day in ["2026-12-01", "2026-12-02", "2026-12-03"] {
            try insert(day, "090000", into: store)
        }
        let free = FreeSpace([0])
        let housekeeper = Housekeeper(store: store, clock: FixedClock(noon(on: "2026-12-04")))

        XCTAssertEqual(try housekeeper.purgeOldest(freeBytes: free.next, targetBytes: 5_000, limit: 2), 2)
        XCTAssertEqual(try store.chunks(withAudio: .kept).count, 1)
    }

    func testPurgeNeverTouchesTheLastDay() throws {
        let store = try Store(url: storeURL)
        let morning = try insert("2026-12-04", "090000", into: store)
        let laterMorning = try insert("2026-12-04", "100000", into: store)
        let old = try insert("2026-12-02", "090000", into: store)
        let free = FreeSpace([0])
        let housekeeper = Housekeeper(store: store, clock: FixedClock(noon(on: "2026-12-04")))

        // Only 12-02 is more than 24 hours old; the two from this morning stay whatever the disk says.
        XCTAssertEqual(try housekeeper.purgeOldest(freeBytes: free.next, targetBytes: 5_000), 1)
        XCTAssertEqual(try store.chunks(withAudio: .kept).map(\.id), [morning.id, laterMorning.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: morning.filePath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: laterMorning.filePath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.filePath))
    }

    func testPurgeNeedsNoPurgingWhenThereIsRoom() throws {
        let store = try Store(url: storeURL)
        try insert("2026-12-01", "090000", into: store)
        let housekeeper = Housekeeper(store: store, clock: FixedClock(noon(on: "2026-12-04")))

        XCTAssertEqual(try housekeeper.purgeOldest(freeBytes: { 1_000_000 }, targetBytes: 5_000), 0)
        XCTAssertEqual(try housekeeper.purgeOldest(freeBytes: { nil }, targetBytes: 5_000), 0, "unknown free space: leave the recordings alone")
    }

    func testChunkWhoseFileWasRemovedByHandIsMarkedMissing() throws {
        let store = try Store(url: storeURL)
        let record = try insert("2026-12-04", "090000", into: store)
        try FileManager.default.removeItem(at: URL(fileURLWithPath: record.filePath))

        let outcome = ChunkIndexRepair.repair(store: store, roots: [root], inspect: { _ in nil })
        XCTAssertEqual(outcome.added, [])
        XCTAssertEqual(outcome.missing.map(\.id), [record.id])
        XCTAssertEqual(try store.chunk(id: record.id)?.audioState, .missing)
    }
}

final class ChunkIndexRepairTests: AearTestCase {
    private var root: URL { scratch.appendingPathComponent("Recordings", isDirectory: true) }

    func testFilesWithoutARowAreAdded() throws {
        let store = try Store(url: storeURL)
        let day = StorageLayout.dayDirectory(root: root, day: "2026-12-04")
        let orphan = try writeFile(day.appendingPathComponent("143005.caf"), bytes: 10)
        let withSuffix = try writeFile(day.appendingPathComponent("143005-2.caf"), bytes: 20)
        // Already indexed: left alone, whichever its duration now reads as.
        var indexed = chunkRecord(try writeFile(day.appendingPathComponent("150000.caf"), bytes: 30))
        try store.insertChunk(&indexed)
        // Not a chunk file: ignored.
        try writeFile(day.appendingPathComponent("notes.caf"), bytes: 1)
        try writeFile(day.appendingPathComponent("143005.part"), bytes: 1)
        try writeFile(StorageLayout.dayDirectory(root: root, day: "not-a-day").appendingPathComponent("143005.caf"), bytes: 1)

        let outcome = ChunkIndexRepair.repair(store: store, roots: [root, scratch.appendingPathComponent("Elsewhere")], inspect: { url in url.lastPathComponent == "143005-2.caf" ? 9_000 : 42_000 })
        // Within a second, files are visited by name: "-2" sorts before ".caf".
        XCTAssertEqual(outcome.added.map(\.filePath), [withSuffix.path, orphan.path])
        XCTAssertEqual(outcome.added.map(\.startMS), [ms(hour: 14, minute: 30) + 5_000, ms(hour: 14, minute: 30) + 5_000])
        XCTAssertEqual(outcome.added.map(\.durationMS), [9_000, 42_000])
        XCTAssertEqual(outcome.added.map(\.byteCount), [20, 10])
        XCTAssertEqual(outcome.added.map(\.origin), [.recovered, .recovered])
        XCTAssertEqual(outcome.missing, [])

        let reloaded = try store.chunk(atPath: orphan.path)
        XCTAssertEqual(reloaded?.day, "2026-12-04")
        XCTAssertEqual(reloaded?.deviceName, "未知")
        XCTAssertEqual(try store.chunk(id: indexed.id), indexed)

        // A second pass finds nothing new.
        XCTAssertEqual(ChunkIndexRepair.repair(store: store, roots: [root], inspect: { _ in 42_000 }).added, [])
    }

    func testUnreadableFileIsLeftForLater() throws {
        let store = try Store(url: storeURL)
        let day = StorageLayout.dayDirectory(root: root, day: "2026-12-04")
        try writeFile(day.appendingPathComponent("143005.caf"), bytes: 10)

        let outcome = ChunkIndexRepair.repair(store: store, roots: [root], inspect: { _ in nil })
        XCTAssertTrue(outcome.added.isEmpty)
        XCTAssertEqual(try store.chunkCount(), 0)
    }
}
