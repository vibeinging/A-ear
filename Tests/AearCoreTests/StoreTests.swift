import XCTest
@testable import AearCore

final class StoreTests: AearTestCase {
    private var record: ChunkRecord {
        ChunkRecord(
            startMS: 1_000, durationMS: 2_000, day: "2026-12-04", filePath: "/tmp/a.caf",
            byteCount: 300, deviceName: "麦克风", droppedFrames: 4, origin: .replay
        )
    }

    func testChunkRoundTrip() throws {
        let store = try Store(url: storeURL)
        var inserted = record
        try store.insertChunk(&inserted)
        XCTAssertGreaterThan(inserted.id, 0)

        XCTAssertEqual(try store.chunk(atPath: "/tmp/a.caf"), inserted)
        XCTAssertEqual(try store.chunk(id: inserted.id), inserted)
    }

    func testSamePathCannotBeIndexedTwice() throws {
        let store = try Store(url: storeURL)
        var first = record
        var second = record
        try store.insertChunk(&first)
        XCTAssertThrowsError(try store.insertChunk(&second))
        XCTAssertEqual(try store.chunkCount(), 1)
    }

    func testUpdateKeepsTheRowQueryableByItsNewPath() throws {
        let store = try Store(url: storeURL)
        var inserted = record
        try store.insertChunk(&inserted)
        inserted.filePath = "/tmp/b.caf"
        inserted.audioState = .expired
        try store.updateChunk(inserted)

        XCTAssertNil(try store.chunk(atPath: "/tmp/a.caf"))
        XCTAssertEqual(try store.chunk(atPath: "/tmp/b.caf"), inserted)
    }

    func testChunksOfDayAreOldestFirst() throws {
        let store = try Store(url: storeURL)
        for (start, path) in [(Int64(300), "c"), (Int64(100), "a"), (Int64(200), "b")] {
            var chunk = record
            chunk.startMS = start
            chunk.filePath = "/tmp/\(path).caf"
            try store.insertChunk(&chunk)
        }
        XCTAssertEqual(try store.chunks(onDay: "2026-12-04").map(\.startMS), [100, 200, 300])
        XCTAssertTrue(try store.chunks(onDay: "2026-12-05").isEmpty)
    }

    func testRecordedTimeCountsChunksWhoseAudioIsGone() throws {
        let store = try Store(url: storeURL)
        var kept = record
        try store.insertChunk(&kept)
        var expired = record
        expired.filePath = "/tmp/b.caf"
        expired.audioState = .expired
        try store.insertChunk(&expired)

        XCTAssertEqual(try store.recordedMS(onDay: "2026-12-04"), 4_000)
        XCTAssertEqual(try store.chunks(withAudio: .kept).map(\.filePath), ["/tmp/a.caf"])
        XCTAssertEqual(try store.chunks(withAudio: .expired).map(\.filePath), ["/tmp/b.caf"])
    }

    func testChunkLimitAppliesToTheOldest() throws {
        let store = try Store(url: storeURL)
        for (start, path) in [(Int64(300), "c"), (Int64(100), "a"), (Int64(200), "b")] {
            var chunk = record
            chunk.startMS = start
            chunk.filePath = "/tmp/\(path).caf"
            try store.insertChunk(&chunk)
        }
        XCTAssertEqual(try store.chunks(withAudio: .kept, limit: 2).map(\.startMS), [100, 200])
    }

    func testEventsComeNewestFirst() throws {
        let store = try Store(url: storeURL)
        try store.addEvent(.started, "麦克风", at: 1_000)
        try store.addEvent(.stopped, at: 2_000)
        try store.addEvent(.error, "磁盘写不进去", at: 3_000)

        let events = try store.events()
        XCTAssertEqual(events.map(\.kind), [.error, .stopped, .started])
        XCTAssertEqual(events[0].message, "磁盘写不进去")
        XCTAssertEqual(events[2].message, "麦克风")
        XCTAssertEqual(try store.events(limit: 1).map(\.kind), [.error])
    }

    func testSettingsRoundTrip() throws {
        let store = try Store(url: storeURL)
        XCTAssertNil(store.value("settings", as: AppSettings.self))

        var settings = AppSettings()
        settings.retention = RetentionPolicy(days: 7)
        settings.hotkey = HotkeyBinding(keyCode: 15, modifiers: [.option, .command])
        try store.setValue("settings", settings)

        XCTAssertEqual(store.value("settings", as: AppSettings.self), settings)
        try store.removeValue("settings")
        XCTAssertNil(store.value("settings", as: AppSettings.self))
    }

    func testSettingsStoreFallsBackToDefaults() throws {
        let store = try Store(url: storeURL)
        let settingsStore = SettingsStore(store: store)
        XCTAssertEqual(settingsStore.load(), AppSettings())

        var settings = AppSettings()
        settings.startRecordingAtLaunch = false
        try settingsStore.save(settings)
        XCTAssertEqual(settingsStore.load(), settings)
    }

    func testFailedTransactionKeepsNothing() throws {
        let store = try Store(url: storeURL)
        XCTAssertThrowsError(try store.transaction {
            try store.setValue("a", 1)
            throw CocoaError(.userCancelled)
        })
        XCTAssertNil(store.value("a", as: Int.self))

        try store.transaction {
            try store.setValue("a", 1)
            try store.setValue("b", 2)
        }
        XCTAssertEqual(store.value("a", as: Int.self), 1)
        XCTAssertEqual(store.value("b", as: Int.self), 2)
    }

    func testOpeningTwiceFindsTheSameData() throws {
        var inserted = record
        try Store(url: storeURL).insertChunk(&inserted)
        XCTAssertEqual(try Store(url: storeURL).chunk(id: inserted.id), inserted)
    }

    func testReadConnectionSeesCommittedAndInTransactionReads() throws {
        let store = try Store(url: storeURL)
        var initial = record
        try store.insertChunk(&initial)

        let readerDone = expectation(description: "concurrent reads finish during write tx")
        let enteredTx = DispatchSemaphore(value: 0)

        try store.transaction {
            try store.setValue("in_tx_key", "visible_inside_tx")
            XCTAssertEqual(store.value("in_tx_key", as: String.self), "visible_inside_tx")

            DispatchQueue.global(qos: .userInitiated).async {
                let readBack = try? store.chunk(id: initial.id)
                XCTAssertEqual(readBack, initial)
                XCTAssertNil(store.value("in_tx_key", as: String.self))
                enteredTx.signal()
                readerDone.fulfill()
            }
            _ = enteredTx.wait(timeout: .now() + 2)
        }

        wait(for: [readerDone], timeout: 3)
        XCTAssertEqual(store.value("in_tx_key", as: String.self), "visible_inside_tx")
    }
}
