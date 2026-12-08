import XCTest
@testable import AearCore

final class IOSReliabilityTests: AearTestCase {
    func testResolvedFileURLRecoversMovedSandboxContainer() throws {
        let day = "2026-12-07"
        let actualURL = StorageLayout.dayDirectory(root: StorageLayout.defaultRecordingsDirectory, day: day)
            .appendingPathComponent("145639.m4a")
        try writeFile(actualURL, bytes: 1024)

        let stalePath = "/var/mobile/Containers/Data/Application/OLD-UUID-1234/Library/Application Support/A-ear/Recordings/\(day)/145639.m4a"
        let chunk = ChunkRecord(
            id: 1,
            startMS: ms(hour: 14, minute: 56, day: day),
            durationMS: 24_000,
            day: day,
            filePath: stalePath,
            byteCount: 1024,
            deviceName: "iPhone"
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: stalePath))
        XCTAssertEqual(chunk.resolvedFileURL().standardizedFileURL, actualURL.standardizedFileURL)
    }

    func testSaveDraftSegmentsAppearsOnDayWhileAwaitingOfflineRefinement() throws {
        let store = try Store(url: storeURL)
        let day = "2026-12-07"
        let audio = StorageLayout.dayDirectory(root: StorageLayout.defaultRecordingsDirectory, day: day)
            .appendingPathComponent("150000.m4a")
        try writeFile(audio, bytes: 512)

        let start = ms(hour: 15, minute: 0, day: day)
        var chunk = ChunkRecord(startMS: start, durationMS: 30_000, day: day, filePath: audio.path, byteCount: 512, deviceName: "iPhone")
        try store.insertChunk(&chunk)

        let drafts = [
            SegmentRecord(chunkID: chunk.id, startMS: start + 1_000, endMS: start + 3_500, day: day, text: "先记录一句实时识别的草稿"),
            SegmentRecord(chunkID: chunk.id, startMS: start + 4_000, endMS: start + 7_000, day: day, text: "第二句也先落地保存"),
        ]
        try store.saveDraftSegments(drafts, forChunkID: chunk.id)

        XCTAssertEqual(try store.segments(onDay: day).map(\.text), ["先记录一句实时识别的草稿", "第二句也先落地保存"])
        XCTAssertEqual(try store.chunksAwaitingTranscription().map(\.id), [chunk.id])
        XCTAssertNil(try store.transcript(chunkID: chunk.id))
    }

    func testQueueReplacesDraftsOnSuccessAndPreservesDraftsOnEmptyOrError() async throws {
        let store = try Store(url: storeURL)
        let day = "2026-12-07"

        func makeChunkWithDraft(_ stem: String, startOffsetMin: Int, draftText: String) throws -> ChunkRecord {
            let url = StorageLayout.dayDirectory(root: StorageLayout.defaultRecordingsDirectory, day: day)
                .appendingPathComponent("\(stem).m4a")
            try writeFile(url, bytes: 512)
            let start = ms(hour: 15, minute: startOffsetMin, day: day)
            var record = ChunkRecord(startMS: start, durationMS: 30_000, day: day, filePath: url.path, byteCount: 512, deviceName: "iPhone")
            try store.insertChunk(&record)
            try store.saveDraftSegments([
                SegmentRecord(chunkID: record.id, startMS: start + 1_000, endMS: start + 3_000, day: day, text: draftText),
            ], forChunkID: record.id)
            return record
        }

        let chunkSuccess = try makeChunkWithDraft("150000", startOffsetMin: 0, draftText: "实时草稿一")
        let chunkEmpty = try makeChunkWithDraft("150500", startOffsetMin: 5, draftText: "离线返回空但草稿不能丢")
        let chunkFailed = try makeChunkWithDraft("151000", startOffsetMin: 10, draftText: "离线报错但草稿也不能丢")

        let transcriber = FakeTranscriber([
            "150000.m4a": .success(TranscriptOutcome(
                engine: "speechTranscriber",
                segments: [TranscribedSegment(startMS: 1_000, endMS: 3_000, text: "离线精校版一")]
            )),
            "150500.m4a": .success(TranscriptOutcome(engine: "speechTranscriber", segments: [])),
            "151000.m4a": .failure(FakeTranscriber.Refused()),
        ])

        let queue = TranscriptionQueue(store: store, transcriber: transcriber)
        await queue.run()

        XCTAssertEqual(try store.segments(chunkID: chunkSuccess.id).map(\.text), ["离线精校版一"])
        XCTAssertEqual(try store.transcript(chunkID: chunkSuccess.id)?.state, .done)

        XCTAssertEqual(try store.segments(chunkID: chunkEmpty.id).map(\.text), ["离线返回空但草稿不能丢"])
        XCTAssertEqual(try store.transcript(chunkID: chunkEmpty.id)?.state, .done)
        XCTAssertEqual(try store.transcript(chunkID: chunkEmpty.id)?.engine, "liveDraftFallback")

        XCTAssertEqual(try store.segments(chunkID: chunkFailed.id).map(\.text), ["离线报错但草稿也不能丢"])
        XCTAssertEqual(try store.transcript(chunkID: chunkFailed.id)?.state, .failed)
        XCTAssertEqual(try store.latestFailedTranscriptError(), "语言包没装")
    }
}
