import XCTest
@testable import AearCore

final class TranscriptStoreTests: AearTestCase {
    private var store: Store!
    private var root: URL { scratch.appendingPathComponent("Recordings", isDirectory: true) }

    override func setUpWithError() throws {
        try super.setUpWithError()
        store = try Store(url: storeURL)
    }

    /// A chunk starting at 14:30:00, with a file on disk.
    private func insert(_ stem: String = "143000", day: String = "2026-12-04") throws -> ChunkRecord {
        let url = try writeFile(StorageLayout.dayDirectory(root: root, day: day).appendingPathComponent("\(stem).caf"), bytes: 100)
        var record = chunkRecord(url)
        try store.insertChunk(&record)
        return record
    }

    private func sentence(_ text: String, at offsetMS: Int64, lengthMS: Int64 = 2000, chunk: ChunkRecord) -> SegmentRecord {
        SegmentRecord(chunkID: chunk.id, startMS: chunk.startMS + offsetMS, endMS: chunk.startMS + offsetMS + lengthMS, day: chunk.day, text: text)
    }

    func testSentencesComeBackInSpeakingOrderAcrossChunks() throws {
        let first = try insert("143000")
        let second = try insert("143500")
        try store.recordTranscript(
            TranscriptRecord(chunkID: first.id, state: .done, engine: "speechTranscriber", elapsedMS: 900, finishedMS: 1),
            segments: [sentence("第一句", at: 1_000, chunk: first), sentence("第二句", at: 9_000, chunk: first)]
        )
        try store.recordTranscript(
            TranscriptRecord(chunkID: second.id, state: .done, engine: "speechTranscriber", elapsedMS: 800, finishedMS: 2),
            segments: [sentence("第三块的第一句", at: 500, chunk: second)]
        )

        let segments = try store.segments(onDay: "2026-12-04")
        XCTAssertEqual(segments.map(\.text), ["第一句", "第二句", "第三块的第一句"])
        XCTAssertEqual(segments[0].startMS, first.startMS + 1_000)
        XCTAssertEqual(segments[2].chunkID, second.id)
        XCTAssertTrue(try store.segments(onDay: "2026-12-03").isEmpty)
    }

    func testTranscribingAgainReplacesTheSentences() throws {
        let chunk = try insert()
        try store.recordTranscript(TranscriptRecord(chunkID: chunk.id, state: .empty, finishedMS: 1), segments: [])
        try store.recordTranscript(
            TranscriptRecord(chunkID: chunk.id, state: .done, engine: "dictationTranscriber", finishedMS: 2),
            segments: [sentence("重来一次", at: 3_000, chunk: chunk)]
        )

        XCTAssertEqual(try store.segments(onDay: "2026-12-04").count, 1)
        XCTAssertEqual(try store.transcript(chunkID: chunk.id)?.engine, "dictationTranscriber")
        XCTAssertEqual(try store.transcriptCounts(), [.done: 1])
    }

    func testOnlyChunksWithAudioAndWithoutAttemptAreWaiting() throws {
        let waiting = try insert("143000")
        let done = try insert("143500")
        let failed = try insert("150000")
        let gone = try insert("153000")
        try store.recordTranscript(TranscriptRecord(chunkID: done.id, state: .done, finishedMS: 1), segments: [])
        try store.recordTranscript(TranscriptRecord(chunkID: failed.id, state: .failed, error: "语言包没装", finishedMS: 2), segments: [])
        var expired = gone
        expired.audioState = .expired
        try store.updateChunk(expired)

        XCTAssertEqual(try store.chunksAwaitingTranscription().map(\.id), [waiting.id])
        XCTAssertEqual(try store.chunksWithoutTranscript(), 2)

        XCTAssertEqual(try store.retryFailedTranscripts(), 1)
        XCTAssertEqual(try store.chunksAwaitingTranscription().map(\.id), [waiting.id, failed.id])
        XCTAssertEqual(try store.chunksWithoutTranscript(), 2)
    }

    func testMissingChunkHasNoTranscript() throws {
        XCTAssertNil(try store.transcript(chunkID: 99))
        XCTAssertEqual(try store.transcriptCounts(), [:])
        XCTAssertEqual(try store.transcripts(chunkIDs: [1, 2]), [:])
    }
}

final class ConversationGrouperTests: AearTestCase {
    private func segment(_ minute: Int, second: Int = 0, lengthMS: Int64 = 4_000, text: String = "句子") -> SegmentRecord {
        let start = ms(hour: 14, minute: minute) + Int64(second) * 1000
        return SegmentRecord(chunkID: 1, startMS: start, endMS: start + lengthMS, day: "2026-12-04", text: text)
    }

    func testTalkWithShortGapsIsOneConversation() {
        let sentences = [segment(0), segment(2), segment(4, second: 30)]
        let conversations = ConversationGrouper.group(sentences)

        XCTAssertEqual(conversations.count, 1)
        XCTAssertEqual(conversations[0].segments.map(\.text), ["句子", "句子", "句子"])
        XCTAssertEqual(conversations[0].startMS, ms(hour: 14, minute: 0))
        XCTAssertEqual(conversations[0].endMS, ms(hour: 14, minute: 4) + 34_000)
    }

    func testFiveMinutesOfSilenceStartsANewConversation() {
        // 0:00–0:04, 2:00–2:04, then five minutes and one second of silence.
        let conversations = ConversationGrouper.group([segment(0), segment(2), segment(7, second: 5), segment(9)])

        XCTAssertEqual(conversations.count, 2)
        XCTAssertEqual(conversations[0].segments.count, 2)
        XCTAssertEqual(conversations[0].endMS, ms(hour: 14, minute: 2) + 4_000)
        XCTAssertEqual(conversations[1].segments.count, 2)
        XCTAssertEqual(conversations[1].startMS, ms(hour: 14, minute: 7) + 5_000)
    }

    func testExactlyFiveMinutesIsEnoughToStartANewConversation() {
        // Each sentence lasts four seconds, so 0:00–0:04 and 5:04–5:08 are five minutes apart.
        XCTAssertEqual(ConversationGrouper.group([segment(0), segment(5, second: 4)]).count, 2)
        XCTAssertEqual(ConversationGrouper.group([segment(0), segment(5, second: 3)]).count, 1)
    }

    func testCustomGap() {
        // A short gap for the test's sake: one minute apart is already a new conversation.
        let conversations = ConversationGrouper.group([segment(0), segment(2)], gapMS: 60_000)

        XCTAssertEqual(conversations.count, 2)
    }

    func testSentencesAreGroupedInTimeOrderWhateverTheyArriveIn() {
        let sentences = [segment(20), segment(0), segment(21)]
        let conversations = ConversationGrouper.group(sentences)

        XCTAssertEqual(conversations.map(\.startMS), [ms(hour: 14, minute: 0), ms(hour: 14, minute: 20)])
    }

    func testNothingInNothingOut() {
        XCTAssertTrue(ConversationGrouper.group([]).isEmpty)
    }

    func testBackToBackCalendarWindowsSplitEvenWithoutSilenceAndKeepIntraMeetingSilenceTogether() {
        let meetingA = ConversationContextWindow(id: "m1", startMS: ms(hour: 14, minute: 0), endMS: ms(hour: 14, minute: 30))
        let meetingB = ConversationContextWindow(id: "m2", startMS: ms(hour: 14, minute: 30) + 1, endMS: ms(hour: 15, minute: 0))

        // Inside meeting A there is an 8-minute silence (14:05 -> 14:13), then meeting B starts 10s after 14:29:55.
        let segs = [
            segment(5, text: "需求同步开始"),
            segment(13, text: "继续看原型"),
            segment(29, second: 55, text: "需求会结束"),
            segment(30, second: 5, text: "技术评审开始"),
        ]
        let conversations = ConversationGrouper.group(segs, windows: [meetingA, meetingB])

        XCTAssertEqual(conversations.count, 2)
        XCTAssertEqual(conversations[0].segments.count, 3)
        XCTAssertEqual(conversations[1].segments.count, 1)
    }

    func testDualTrackCallBoundarySplitsFromOfflineTalk() {
        let offline = SegmentRecord(chunkID: 1, startMS: ms(hour: 14, minute: 0), endMS: ms(hour: 14, minute: 0) + 4_000, day: "2026-12-04", text: "准备进腾讯会议")
        let callMe = SegmentRecord(chunkID: 2, startMS: ms(hour: 14, minute: 0) + 15_000, endMS: ms(hour: 14, minute: 0) + 20_000, day: "2026-12-04", text: "喂听得到吗", speakerLabel: "我")
        let callOther = SegmentRecord(chunkID: 2, startMS: ms(hour: 14, minute: 0) + 22_000, endMS: ms(hour: 14, minute: 0) + 26_000, day: "2026-12-04", text: "听得到", speakerLabel: "对方")
        let afterCall = SegmentRecord(chunkID: 3, startMS: ms(hour: 14, minute: 0) + 40_000, endMS: ms(hour: 14, minute: 0) + 45_000, day: "2026-12-04", text: "终于挂了")

        let conversations = ConversationGrouper.group([offline, callMe, callOther, afterCall])
        XCTAssertEqual(conversations.count, 3)
        XCTAssertEqual(conversations[1].segments.count, 2)
    }

    func testAutoSummaryWaitsForSettlementAndFiltersSmallTalk() {
        // 3 short sentences: even after 10 minutes of silence, should NOT auto-summarize.
        let smallTalk = Conversation(startMS: ms(hour: 14, minute: 0), endMS: ms(hour: 14, minute: 1), segments: [
            segment(0, text: "中午吃啥"),
            segment(0, second: 10, text: "去楼下吃面吧"),
            segment(0, second: 20, text: "行"),
        ])
        XCTAssertFalse(ConversationGrouper.isReadyForAutoSummary(smallTalk, nowMS: ms(hour: 14, minute: 15)))

        // 10 sentences: NOT ready while still active (quiet 2 min), READY once quiet >= 5 min.
        let tenSegs = (0..<10).map { i in segment(0, second: i * 5, text: "讨论第\(i)个功能方案") }
        let substantive = Conversation(startMS: tenSegs.first!.startMS, endMS: tenSegs.last!.endMS, segments: tenSegs)
        XCTAssertFalse(ConversationGrouper.isReadyForAutoSummary(substantive, nowMS: substantive.endMS + 2 * 60_000))
        XCTAssertTrue(ConversationGrouper.isReadyForAutoSummary(substantive, nowMS: substantive.endMS + 5 * 60_000))
    }

    func testAutoSummaryTriggersPromptlyAfterCallEnds() {
        let callSegs = [
            SegmentRecord(chunkID: 10, startMS: ms(hour: 14, minute: 0), endMS: ms(hour: 14, minute: 0) + 4_000, day: "2026-12-04", text: "今天同步一下进度", speakerLabel: "我"),
            SegmentRecord(chunkID: 10, startMS: ms(hour: 14, minute: 0) + 10_000, endMS: ms(hour: 14, minute: 0) + 14_000, day: "2026-12-04", text: "接口已经联调好了", speakerLabel: "对方"),
            SegmentRecord(chunkID: 10, startMS: ms(hour: 14, minute: 0) + 20_000, endMS: ms(hour: 14, minute: 0) + 24_000, day: "2026-12-04", text: "那明天提测", speakerLabel: "我"),
            SegmentRecord(chunkID: 10, startMS: ms(hour: 14, minute: 0) + 30_000, endMS: ms(hour: 14, minute: 0) + 34_000, day: "2026-12-04", text: "好的没问题", speakerLabel: "对方"),
        ]
        let conv = Conversation(startMS: callSegs.first!.startMS, endMS: callSegs.last!.endMS, segments: callSegs)
        let afterOneMin = conv.endMS + 65_000

        // Still in call -> do NOT summarize yet.
        XCTAssertFalse(ConversationGrouper.isReadyForAutoSummary(conv, nowMS: afterOneMin, isCallCurrentlyActive: true))
        // Call hung up -> summarize promptly after 1-min grace.
        XCTAssertTrue(ConversationGrouper.isReadyForAutoSummary(conv, nowMS: afterOneMin, isCallCurrentlyActive: false))
    }

    func testAutoSummarySkipsAmbientBystanderChatterWhenSelfVoiceprintEnrolled() {
        let tenAmbient = (0..<10).map { i in
            SegmentRecord(chunkID: 20, startMS: ms(hour: 14, minute: 0) + Int64(i * 5_000), endMS: ms(hour: 14, minute: 0) + Int64(i * 5_000 + 4_000), day: "2026-12-04", text: "隔壁组正在讨论别的项目接口方案\(i)")
        }
        let ambientConv = Conversation(startMS: tenAmbient.first!.startMS, endMS: tenAmbient.last!.endMS, segments: tenAmbient)
        let settledNow = ambientConv.endMS + 6 * 60_000

        // When user has enrolled their own voiceprint, ambient chatter where "我" never spoke is skipped.
        XCTAssertFalse(
            ConversationGrouper.isReadyForAutoSummary(
                ambientConv,
                nowMS: settledNow,
                requireSelfParticipation: true,
                selfSpeakerID: "spk_self"
            )
        )

        // Once "我" participates in the conversation, it becomes eligible.
        var withSelf = tenAmbient
        withSelf[3].speakerID = "spk_self"
        withSelf[3].speakerLabel = "我"
        let selfConv = Conversation(startMS: withSelf.first!.startMS, endMS: withSelf.last!.endMS, segments: withSelf)
        XCTAssertTrue(
            ConversationGrouper.isReadyForAutoSummary(
                selfConv,
                nowMS: settledNow,
                requireSelfParticipation: true,
                selfSpeakerID: "spk_self"
            )
        )

        // A scheduled calendar meeting still auto-summarizes even if the user mostly listened.
        let meeting = ConversationContextWindow(id: "cal1", startMS: ambientConv.startMS - 60_000, endMS: ambientConv.endMS + 60_000)
        XCTAssertTrue(
            ConversationGrouper.isReadyForAutoSummary(
                ambientConv,
                nowMS: settledNow,
                windows: [meeting],
                requireSelfParticipation: true,
                selfSpeakerID: "spk_self"
            )
        )
    }

    func testDualTrackMeetingStaysUnifiedAcrossSoloSpeakerChunk() {
        // Chunk 10: "我" + "对方"; Chunk 11: solo "我" presenting for 5 minutes (no "对方" segments);
        // Chunk 12: "我" + "对方". Must remain ONE unified conversation, not split into 3.
        let segs = [
            SegmentRecord(id: 1, chunkID: 10, startMS: ms(hour: 14, minute: 0), endMS: ms(hour: 14, minute: 0) + 4_000, day: "2026-12-14", text: "我来共享屏幕讲下架构", speakerID: "spk_self", speakerLabel: "我", speakerSource: .auto, speakerScore: nil),
            SegmentRecord(id: 2, chunkID: 10, startMS: ms(hour: 14, minute: 0) + 8_000, endMS: ms(hour: 14, minute: 0) + 12_000, day: "2026-12-14", text: "好，你讲吧", speakerLabel: "对方"),
            SegmentRecord(id: 3, chunkID: 11, startMS: ms(hour: 14, minute: 1), endMS: ms(hour: 14, minute: 1) + 5_000, day: "2026-12-14", text: "第一部分是采集层设计", speakerID: "spk_self", speakerLabel: "我", speakerSource: .auto, speakerScore: nil),
            SegmentRecord(id: 4, chunkID: 11, startMS: ms(hour: 14, minute: 2), endMS: ms(hour: 14, minute: 2) + 5_000, day: "2026-12-14", text: "第二部分是存储和索引", speakerID: "spk_self", speakerLabel: "我", speakerSource: .auto, speakerScore: nil),
            SegmentRecord(id: 5, chunkID: 12, startMS: ms(hour: 14, minute: 3), endMS: ms(hour: 14, minute: 3) + 4_000, day: "2026-12-14", text: "这部分很清楚", speakerLabel: "对方"),
        ]

        // Even without chunk metadata (historical recordings), unscored stereo self-segments keep chunk 11 unified.
        let inferredOnly = ConversationGrouper.group(segs)
        XCTAssertEqual(inferredOnly.count, 1)
        XCTAssertEqual(inferredOnly[0].segments.count, 5)

        // With explicit "+ 系统音频" device metadata, even a single-segment solo chunk stays unified.
        let singleSoloSegs = [segs[0], segs[1], segs[2], segs[4]]
        let chunks = [
            ChunkRecord(id: 10, startMS: ms(hour: 14, minute: 0), durationMS: 60_000, day: "2026-12-14", filePath: "/tmp/c10.caf", byteCount: 100, deviceName: "MN108 + 系统音频"),
            ChunkRecord(id: 11, startMS: ms(hour: 14, minute: 1), durationMS: 60_000, day: "2026-12-14", filePath: "/tmp/c11.caf", byteCount: 100, deviceName: "MN108 + 系统音频"),
            ChunkRecord(id: 12, startMS: ms(hour: 14, minute: 3), durationMS: 60_000, day: "2026-12-14", filePath: "/tmp/c12.caf", byteCount: 100, deviceName: "MN108 + 系统音频"),
        ]
        let callIDs = ConversationGrouper.inferCallChunkIDs(segments: singleSoloSegs, chunks: chunks)
        XCTAssertEqual(callIDs, Set([10, 11, 12]))
        let unified = ConversationGrouper.group(singleSoloSegs, callChunkIDs: callIDs)
        XCTAssertEqual(unified.count, 1)
        XCTAssertEqual(unified[0].segments.count, 4)
    }
}
