import Foundation
import SQLite3
import XCTest
@testable import AearCore

final class SkillAndHandoffTests: AearTestCase {
    private var store: Store!
    private var recordingsRoot: URL { scratch.appendingPathComponent("Recordings", isDirectory: true) }

    override func setUpWithError() throws {
        try super.setUpWithError()
        store = try Store(url: StorageLayout.databaseURL)
    }

    private func insertChunk(_ stem: String, day: String = "2026-12-04") throws -> ChunkRecord {
        let url = try writeFile(StorageLayout.dayDirectory(root: recordingsRoot, day: day).appendingPathComponent("\(stem).caf"), bytes: 128)
        var record = chunkRecord(url)
        try store.insertChunk(&record)
        return record
    }

    func testSpeakerFieldsPersistAndMigrateOnLegacyDatabase() throws {
        // Create a legacy database whose `segments` table lacks speaker columns.
        let legacyURL = scratch.appendingPathComponent("legacy.sqlite3")
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(legacyURL.path, &handle), SQLITE_OK)
        let createSQL = """
        CREATE TABLE segments (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            chunkID INTEGER NOT NULL,
            startMS INTEGER NOT NULL,
            endMS INTEGER NOT NULL,
            day TEXT NOT NULL,
            text TEXT NOT NULL
        );
        INSERT INTO segments (chunkID, startMS, endMS, day, text) VALUES (1, 1000, 2000, '2026-12-04', '旧数据');
        """
        XCTAssertEqual(sqlite3_exec(handle, createSQL, nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)

        // Opening via Store automatically adds speakerID and speakerLabel columns.
        let migrated = try Store(url: legacyURL)
        let rows = try migrated.segments(onDay: "2026-12-04")
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].text, "旧数据")
        XCTAssertNil(rows[0].speakerID)
        XCTAssertNil(rows[0].speakerLabel)

        try migrated.updateSegmentSpeaker(segmentID: rows[0].id, speakerID: "spk_self", speakerLabel: "我")
        let updated = try migrated.segments(onDay: "2026-12-04")
        XCTAssertEqual(updated[0].speakerID, "spk_self")
        XCTAssertEqual(updated[0].speakerLabel, "我")

        try migrated.upsertSpeaker(SpeakerRecord(id: "spk_self", name: "我", isSelf: true, source: .localModel, updatedMS: 1234))
        try migrated.upsertSpeaker(SpeakerRecord(id: "spk_2", name: "张三", isSelf: false, source: .onlineAPI, updatedMS: 1235))
        let speakers = try migrated.speakers()
        XCTAssertEqual(speakers.map(\.name), ["我", "张三"])
        XCTAssertEqual(speakers[0].source, .localModel)
        XCTAssertEqual(speakers[1].source, .onlineAPI)
    }

    func testSyncDayWritesCanonicalTranscriptAndTracksPendingChunksAndSpeakers() throws {
        let doneChunk = try insertChunk("143000")
        _ = try insertChunk("143500") // pending
        let failedChunk = try insertChunk("144000")
        try store.recordTranscript(
            TranscriptRecord(chunkID: doneChunk.id, state: .done, engine: "speechTranscriber", elapsedMS: 500, finishedMS: 1),
            segments: [
                SegmentRecord(chunkID: doneChunk.id, startMS: doneChunk.startMS + 1_000, endMS: doneChunk.startMS + 3_000, day: "2026-12-04", text: "今天下午三点开评审会", speakerID: "spk_1", speakerLabel: "我"),
                SegmentRecord(chunkID: doneChunk.id, startMS: doneChunk.startMS + 4_000, endMS: doneChunk.startMS + 6_000, day: "2026-12-04", text: "好的，我来准备文档"),
            ]
        )
        try store.recordTranscript(
            TranscriptRecord(chunkID: failedChunk.id, state: .failed, error: "超时", finishedMS: 2),
            segments: []
        )

        let output = try XCTUnwrap(DayExporter.syncDay(
            "2026-12-04",
            from: store,
            to: StorageLayout.transcriptsDirectory,
            nowMS: ms(hour: 14, minute: 45),
            timeZone: TimeZone(secondsFromGMT: 8 * 3600)!
        ))
        XCTAssertEqual(output.directory.lastPathComponent, "2026-12-04")
        XCTAssertEqual(output.sentenceCount, 2)

        let markdown = try String(contentsOf: output.transcriptMarkdown, encoding: .utf8)
        XCTAssertTrue(markdown.contains("[14:30:01] 我：今天下午三点开评审会"), markdown)
        XCTAssertTrue(markdown.contains("[14:30:04] 好的，我来准备文档"), markdown)

        let manifest = try JSONDecoder().decode(HandoffManifest.self, from: Data(contentsOf: output.manifest))
        XCTAssertEqual(manifest.conversations, 1)
        XCTAssertEqual(manifest.sentences, 2)
        XCTAssertEqual(manifest.pendingChunks, 1)
        XCTAssertEqual(manifest.failedChunks, 1)
        XCTAssertEqual(manifest.speakerDiarization, "off")

        let transcript = try JSONDecoder().decode(HandoffTranscript.self, from: Data(contentsOf: output.transcriptJSON))
        XCTAssertEqual(transcript.conversations[0].sentences[0].speaker, "我")
        XCTAssertEqual(transcript.conversations[0].sentences[0].speakerID, "spk_1")
        XCTAssertNil(transcript.conversations[0].sentences[1].speaker)
    }

    func testSkillExportAndPythonReaderScriptWorkEndToEnd() throws {
        let chunk = try insertChunk("093000")
        try store.recordTranscript(
            TranscriptRecord(chunkID: chunk.id, state: .done, engine: "speechTranscriber", elapsedMS: 200, finishedMS: 1),
            segments: [
                SegmentRecord(chunkID: chunk.id, startMS: chunk.startMS + 2_000, endMS: chunk.startMS + 5_000, day: "2026-12-04", text: "确认下周五上线 A-ear 新版本", speakerID: "spk_1", speakerLabel: "我"),
            ]
        )
        try RuntimePaths.write(recordingsDirectory: recordingsRoot)
        _ = try DayExporter.syncAllDays(from: store)

        let skillDir = scratch.appendingPathComponent("exported-skill/a-ear", isDirectory: true)
        let exported = try SkillExporter.export(
            to: skillDir,
            config: .init(dataDirectory: StorageLayout.applicationSupportDirectory, recordingsDirectory: recordingsRoot)
        )

        let skillText = try String(contentsOf: exported.skillMarkdown, encoding: .utf8)
        XCTAssertTrue(skillText.contains("name: a-ear"))
        XCTAssertTrue(skillText.contains(StorageLayout.applicationSupportDirectory.path))
        XCTAssertTrue(skillText.contains(StorageLayout.transcriptsDirectory.path))
        XCTAssertTrue(skillText.contains("aear_read.py"))
        XCTAssertTrue(skillText.contains("正式会议纪要整理规范"))
        XCTAssertTrue(skillText.contains("### 核心结论："))
        XCTAssertTrue(skillText.contains("### 现有业务痛点梳理"))
        XCTAssertTrue(skillText.contains("### 需求与落地路径规划"))
        XCTAssertTrue(skillText.contains("### 后续行动安排"))
        XCTAssertTrue(skillText.contains("## 待办"))
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: exported.readerScript.path))

        // Run the exported Python read-only script against our scratch SQLite database.
        let statusOutput = try runPython(exported.readerScript, args: ["status", "--json"])
        let statusJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(statusOutput.utf8)) as? [String: Any])
        XCTAssertEqual(statusJSON["pendingChunks"] as? Int, 0)
        let paths = try XCTUnwrap(statusJSON["paths"] as? [String: Any])
        XCTAssertEqual(paths["recordingsDir"] as? String, recordingsRoot.path)

        let readOutput = try runPython(exported.readerScript, args: ["read", "2026-12-04", "--json"])
        let readJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(readOutput.utf8)) as? [String: Any])
        let conversations = try XCTUnwrap(readJSON["conversations"] as? [[String: Any]])
        XCTAssertEqual(conversations.count, 1)
        let sentences = try XCTUnwrap(conversations[0]["sentences"] as? [[String: Any]])
        XCTAssertEqual(sentences[0]["speaker"] as? String, "我")
        XCTAssertEqual(sentences[0]["text"] as? String, "确认下周五上线 A-ear 新版本")

        let searchOutput = try runPython(exported.readerScript, args: ["search", "上线", "--days", "0", "--json"])
        let searchJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(searchOutput.utf8)) as? [String: Any])
        XCTAssertEqual(searchJSON["count"] as? Int, 1)

        // Custom edited SKILL.md overrides default template on export.
        let customDir = scratch.appendingPathComponent("custom-skill/a-ear", isDirectory: true)
        let customOut = try SkillExporter.export(
            to: customDir,
            config: .init(dataDirectory: StorageLayout.applicationSupportDirectory, customSkillMarkdown: "---\nname: a-ear\n---\n# 自定义规则\n")
        )
        XCTAssertEqual(try String(contentsOf: customOut.skillMarkdown, encoding: .utf8), "---\nname: a-ear\n---\n# 自定义规则\n")
    }

    func testDaySummariesSearchRecentAndSpeakerRenameDelete() throws {
        let day1Chunk = try insertChunk("093000", day: "2026-12-03")
        let day2Chunk = try insertChunk("143000", day: "2026-12-04")

        try store.upsertSpeaker(SpeakerRecord(id: "spk_self", name: "我", isSelf: true, source: .manual, updatedMS: 1))
        try store.upsertSpeaker(SpeakerRecord(id: "spk_a", name: "同事 A", isSelf: false, source: .manual, updatedMS: 2))

        try store.recordTranscript(
            TranscriptRecord(chunkID: day1Chunk.id, state: .done, engine: "speech", finishedMS: 1),
            segments: [
                SegmentRecord(chunkID: day1Chunk.id, startMS: day1Chunk.startMS + 1_000, endMS: day1Chunk.startMS + 3_000, day: "2026-12-03", text: "昨天讨论了存储方案", speakerID: "spk_a", speakerLabel: "同事 A"),
            ]
        )
        try store.recordTranscript(
            TranscriptRecord(chunkID: day2Chunk.id, state: .done, engine: "speech", finishedMS: 2),
            segments: [
                SegmentRecord(chunkID: day2Chunk.id, startMS: day2Chunk.startMS + 1_000, endMS: day2Chunk.startMS + 3_000, day: "2026-12-04", text: "今天确认液态玻璃设计", speakerID: "spk_self", speakerLabel: "我"),
                SegmentRecord(chunkID: day2Chunk.id, startMS: day2Chunk.startMS + 5_000, endMS: day2Chunk.startMS + 7_000, day: "2026-12-04", text: "存储位置支持外置盘", speakerID: "spk_a", speakerLabel: "同事 A"),
            ]
        )

        let summaries = try store.daySummaries()
        XCTAssertEqual(summaries.map(\.day), ["2026-12-04", "2026-12-03"])
        XCTAssertEqual(summaries[0].sentenceCount, 2)
        XCTAssertEqual(summaries[0].chunkCount, 1)
        XCTAssertEqual(summaries[1].sentenceCount, 1)

        let hits = try store.searchSegments(query: "存储")
        XCTAssertEqual(hits.count, 2)
        XCTAssertEqual(hits[0].day, "2026-12-04")

        let filtered = try store.searchSegments(query: "存储", sinceDay: "2026-12-04", speakerID: "spk_a")
        XCTAssertEqual(filtered.count, 1)
        XCTAssertEqual(filtered[0].text, "存储位置支持外置盘")

        let recent = try store.recentSegments(limit: 2)
        XCTAssertEqual(recent.map(\.text), ["今天确认液态玻璃设计", "存储位置支持外置盘"])

        let since = try store.segments(sinceMS: day2Chunk.startMS + 4_000)
        XCTAssertEqual(since.map(\.text), ["存储位置支持外置盘"])

        try store.renameSpeaker(id: "spk_a", name: "老张", updatedMS: 10)
        XCTAssertEqual(try store.segments(onDay: "2026-12-03")[0].speakerLabel, "老张")

        try store.deleteSpeaker(id: "spk_a")
        XCTAssertNil(try store.segments(onDay: "2026-12-03")[0].speakerID)
        XCTAssertNil(try store.segments(onDay: "2026-12-03")[0].speakerLabel)
    }

    func testMoveAllKeptMigratesExistingRecordingsAndUpdatesStorePaths() throws {
        let oldChunk = try insertChunk("100000", day: "2026-12-04")
        let destRoot = scratch.appendingPathComponent("NewDisk/Recordings", isDirectory: true)
        try StorageLayout.ensureDirectory(destRoot)

        let summary = StagingMover.migratableSummary(store: store, excluding: destRoot)
        XCTAssertEqual(summary.count, 1)
        XCTAssertEqual(summary.bytes, 128)

        let outcome = StagingMover.moveAllKept(store: store, to: destRoot)
        XCTAssertEqual(outcome.moved.count, 1)
        XCTAssertTrue(outcome.failed.isEmpty)

        let expectedPath = StorageLayout.dayDirectory(root: destRoot, day: "2026-12-04").appendingPathComponent("100000.caf").standardizedFileURL.path
        XCTAssertEqual(outcome.moved[0].filePath, expectedPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: expectedPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldChunk.filePath))
        XCTAssertEqual(try store.chunk(id: oldChunk.id)?.filePath, expectedPath)

        // Running again finds nothing left to migrate.
        XCTAssertEqual(StagingMover.migratableSummary(store: store, excluding: destRoot).count, 0)
    }

    private func runPython(_ script: URL, args: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", script.path] + args
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        let out = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let err = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, "python3 failed: \(err)")
        return out
    }
}
