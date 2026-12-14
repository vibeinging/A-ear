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

    func testDaySummariesCountsRecordedDurationAndRespectsLimit() throws {
        let store = try Store(url: storeURL)
        var c1 = ChunkRecord(startMS: 1_765_000_000_000, durationMS: 60_000, day: "2026-12-01", filePath: "/tmp/d1-1.caf", byteCount: 100, deviceName: "Mic")
        var c2 = ChunkRecord(startMS: 1_765_000_060_000, durationMS: 45_000, day: "2026-12-01", filePath: "/tmp/d1-2.caf", byteCount: 100, deviceName: "Mic")
        var c3 = ChunkRecord(startMS: 1_765_086_400_000, durationMS: 30_000, day: "2026-12-02", filePath: "/tmp/d2-1.caf", byteCount: 100, deviceName: "Mic")
        var c4 = ChunkRecord(startMS: 1_765_172_800_000, durationMS: 90_000, day: "2026-12-03", filePath: "/tmp/d3-1.caf", byteCount: 100, deviceName: "Mic")
        try store.insertChunk(&c1)
        try store.insertChunk(&c2)
        try store.insertChunk(&c3)
        try store.insertChunk(&c4)

        try store.recordTranscript(
            TranscriptRecord(chunkID: c1.id, state: .done, engine: "test", elapsedMS: 10, finishedMS: 1_765_000_100_000),
            segments: [
                SegmentRecord(chunkID: c1.id, startMS: 1_765_000_001_000, endMS: 1_765_000_004_000, day: "2026-12-01", text: "第一句"),
                SegmentRecord(chunkID: c1.id, startMS: 1_765_000_005_000, endMS: 1_765_000_008_000, day: "2026-12-01", text: "被合并的重复句", mergedIntoID: 1),
            ]
        )
        try store.recordTranscript(
            TranscriptRecord(chunkID: c4.id, state: .done, engine: "test", elapsedMS: 10, finishedMS: 1_765_172_900_000),
            segments: [
                SegmentRecord(chunkID: c4.id, startMS: 1_765_172_801_000, endMS: 1_765_172_804_000, day: "2026-12-03", text: "第三天第一句"),
                SegmentRecord(chunkID: c4.id, startMS: 1_765_172_806_000, endMS: 1_765_172_809_000, day: "2026-12-03", text: "第三天第二句"),
            ]
        )

        let all = try store.daySummaries(limit: 10)
        XCTAssertEqual(all.map(\.day), ["2026-12-03", "2026-12-02", "2026-12-01"])
        XCTAssertEqual(all[0].chunkCount, 1)
        XCTAssertEqual(all[0].recordedMS, 90_000)
        XCTAssertEqual(all[0].sentenceCount, 2)
        XCTAssertEqual(all[1].chunkCount, 1)
        XCTAssertEqual(all[1].recordedMS, 30_000)
        XCTAssertEqual(all[1].sentenceCount, 0)
        XCTAssertEqual(all[2].chunkCount, 2)
        XCTAssertEqual(all[2].recordedMS, 105_000)
        XCTAssertEqual(all[2].sentenceCount, 1) // merged segment excluded

        let limited = try store.daySummaries(limit: 2)
        XCTAssertEqual(limited.map(\.day), ["2026-12-03", "2026-12-02"])
    }

    func testSearchAllMatchesSummariesTodosNotesAndMultiTokenSegments() throws {
        let store = try Store(url: storeURL)
        let day = "2026-12-10"
        let start: Int64 = 1_765_346_400_000
        var chunk = ChunkRecord(startMS: start, durationMS: 60_000, day: day, filePath: "/tmp/search.caf", byteCount: 100, deviceName: "Mic")
        try store.insertChunk(&chunk)

        try store.recordTranscript(
            TranscriptRecord(chunkID: chunk.id, state: .done, engine: "test", elapsedMS: 10, finishedMS: start + 10_000),
            segments: [
                SegmentRecord(chunkID: chunk.id, startMS: start + 1_000, endMS: start + 4_000, day: day, text: "企业级方案明天给最终报价", speakerID: "spk_self", speakerLabel: "我"),
                SegmentRecord(chunkID: chunk.id, startMS: start + 6_000, endMS: start + 9_000, day: day, text: "中午去吃拉面", speakerID: "spk_bob", speakerLabel: "老张"),
            ]
        )
        let segs = try store.segments(onDay: day)

        try store.upsertConversationSummary(ConversationSummaryRecord(
            day: day,
            conversationStartMS: start + 1_000,
            conversationEndMS: start + 9_000,
            title: "Agent 平台商务报价评审",
            summary: "确认企业级方案落地节奏与报价区间。",
            keyPoints: ["明天上午发出商务报价单"],
            actionItems: [ActionItem(id: "a1", owner: "我", task: "发送企业报价单给客户", timeMS: start + 1_000, segmentID: segs[0].id)],
            model: "deepseek-chat"
        ))
        try store.saveManualTodos([ManualTodoRecord(id: "m1", task: "核对企业版报价模板", owner: "我", day: day, createdMS: start + 2_000)])
        var note = NoteRecord(createdMS: start + 3_000, day: day, text: "重点跟进企业版报价折扣", conversationStartMS: start + 1_000)
        try store.insertNote(&note)

        // Multi-token non-adjacent query matches all 4 entity kinds!
        let hits = try store.searchAll(query: "企业 报价")
        let kinds = Set(hits.map(\.kind))
        XCTAssertTrue(kinds.contains(.summary))
        XCTAssertTrue(kinds.contains(.todo))
        XCTAssertTrue(kinds.contains(.note))
        XCTAssertTrue(kinds.contains(.segment))

        // Filtering by speaker restricts to that speaker's segments.
        let bobHits = try store.searchAll(query: "企业 报价", speakerID: "spk_bob")
        XCTAssertTrue(bobHits.isEmpty)
        let selfHits = try store.searchAll(query: "企业 报价", speakerID: "spk_self")
        XCTAssertEqual(selfHits.count, 1)
        XCTAssertEqual(selfHits[0].kind, .segment)
    }

    func testReconcileActionItemsPreservesDoneAndDismissedStateAcrossRegeneration() throws {
        let store = try Store(url: storeURL)
        let day = "2026-12-10"
        let start: Int64 = 1_765_346_400_000
        let initial = ConversationSummaryRecord(
            day: day,
            conversationStartMS: start,
            conversationEndMS: start + 60_000,
            title: "需求对齐",
            summary: "讨论发版清单。",
            keyPoints: ["确认上线时间"],
            actionItems: [
                ActionItem(id: "a1", owner: "我", task: "明天把报价单发给客户", timeMS: start + 1_000, segmentID: 10, isDone: true),
                ActionItem(id: "a2", owner: "老张", task: "整理测试环境日志", timeMS: start + 5_000, segmentID: 11, isDone: false),
            ],
            model: "deepseek-chat"
        )
        try store.upsertConversationSummary(initial)
        // User deletes unwanted action item "a2".
        XCTAssertTrue(try store.deleteActionItem(day: day, conversationStartMS: start, actionItemID: "a2"))

        let stored = try XCTUnwrap(try store.conversationSummaries(onDay: day).first)
        XCTAssertEqual(stored.actionItems.count, 1)
        XCTAssertEqual(stored.dismissedActionTasks, ["整理测试环境日志"])

        // Auto re-summarization returns slightly reworded versions of both tasks + one brand new task.
        let incoming = [
            ActionItem(id: "new-1", owner: "我", task: "明天发送报价单给客户", timeMS: start + 1_000, segmentID: 10, isDone: false),
            ActionItem(id: "new-2", owner: "老张", task: "整理测试环境日志", timeMS: start + 5_000, segmentID: 11, isDone: false),
            ActionItem(id: "new-3", owner: "我", task: "更新接口文档", timeMS: start + 20_000, segmentID: 12, isDone: false),
        ]
        let autoMerged = ConversationSummaryRecord.reconcileActionItems(
            incoming: incoming,
            previous: stored,
            filterDismissed: true
        )
        XCTAssertEqual(autoMerged.actionItems.count, 2)
        XCTAssertTrue(autoMerged.actionItems[0].isDone, "Completed todo state must survive regeneration")
        XCTAssertEqual(autoMerged.actionItems[0].id, "a1")
        XCTAssertEqual(autoMerged.actionItems[1].task, "更新接口文档")
    }

    func testPruneHistoricalMetadataCapsEventsAndDropsOnlyAncientEmptyExpiredChunks() throws {
        let store = try Store(url: storeURL)
        for i in 0..<15 {
            try store.addEvent(.started, "evt-\(i)", at: Int64(1_000 + i))
        }

        // 1) Old expired silent chunk (0 segments) -> SHOULD be pruned
        var oldEmpty = ChunkRecord(startMS: 1000, durationMS: 60_000, day: "2026-01-01", filePath: "/tmp/old-empty.caf", byteCount: 0, deviceName: "Mic", audioState: .expired)
        try store.insertChunk(&oldEmpty)
        try store.recordTranscript(TranscriptRecord(chunkID: oldEmpty.id, state: .empty, engine: "test", finishedMS: 2000), segments: [])

        // 2) Old expired chunk WITH a segment -> must NEVER be pruned
        var oldWithSpeech = ChunkRecord(startMS: 2000, durationMS: 60_000, day: "2026-01-02", filePath: "/tmp/old-speech.caf", byteCount: 0, deviceName: "Mic", audioState: .expired)
        try store.insertChunk(&oldWithSpeech)
        try store.recordTranscript(
            TranscriptRecord(chunkID: oldWithSpeech.id, state: .done, engine: "test", finishedMS: 3000),
            segments: [SegmentRecord(chunkID: oldWithSpeech.id, startMS: 2100, endMS: 2500, day: "2026-01-02", text: "重要历史原话")]
        )

        // 3) Recent expired empty chunk -> must NOT be pruned yet
        var recentEmpty = ChunkRecord(startMS: 3000, durationMS: 60_000, day: "2026-12-01", filePath: "/tmp/recent-empty.caf", byteCount: 0, deviceName: "Mic", audioState: .expired)
        try store.insertChunk(&recentEmpty)
        try store.recordTranscript(TranscriptRecord(chunkID: recentEmpty.id, state: .empty, engine: "test", finishedMS: 4000), segments: [])

        let housekeeper = Housekeeper(store: store)
        let result = try housekeeper.pruneMetadata(today: "2026-12-14", maxEvents: 5, emptyChunkRetentionDays: 90)
        XCTAssertEqual(result.eventsDeleted, 10)
        XCTAssertEqual(result.emptyChunksDeleted, 1)
        XCTAssertEqual(try store.events(limit: 50).count, 5)
        XCTAssertNil(try store.chunk(id: oldEmpty.id))
        XCTAssertNotNil(try store.chunk(id: oldWithSpeech.id))
        XCTAssertNotNil(try store.chunk(id: recentEmpty.id))
    }
}
