import Foundation
import XCTest
@testable import AearCore

final class LLMClientTests: AearTestCase {
    private final class MockTransport: LLMHTTPTransport, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var requests: [URLRequest] = []
        private let handler: @Sendable (URLRequest) throws -> (Data, Int)

        init(handler: @escaping @Sendable (URLRequest) throws -> (Data, Int)) {
            self.handler = handler
        }

        private func record(_ request: URLRequest) {
            lock.lock()
            requests.append(request)
            lock.unlock()
        }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            record(request)
            let (data, code) = try handler(request)
            let http = HTTPURLResponse(
                url: request.url ?? URL(string: "https://example.com")!,
                statusCode: code,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            return (data, http)
        }
    }

    private func chatCompletionJSON(_ content: String) throws -> Data {
        let payload: [String: Any] = [
            "choices": [
                ["message": ["content": content]],
            ],
        ]
        return try JSONSerialization.data(withJSONObject: payload)
    }

    func testLLMSettingsPresetsAndBackwardCompatibleCodable() throws {
        for preset in LLMPreset.allCases {
            XCTAssertFalse(preset.defaultBaseURL.isEmpty)
            XCTAssertFalse(preset.defaultModel.isEmpty)
        }

        var cloud = LLMSettings(enabled: true, preset: .deepseek)
        XCTAssertFalse(cloud.isReady(apiKey: nil))
        XCTAssertFalse(cloud.isReady(apiKey: "   "))
        XCTAssertTrue(cloud.isReady(apiKey: "sk-123456"))

        cloud.applyPreset(.ollama)
        XCTAssertEqual(cloud.baseURL, LLMPreset.ollama.defaultBaseURL)
        XCTAssertEqual(cloud.model, LLMPreset.ollama.defaultModel)
        XCTAssertTrue(cloud.isReady(apiKey: nil))

        // Legacy AppSettings JSON lacking `llm` decodes cleanly with default LLMSettings().
        let legacyJSON = #"{"startRecordingAtLaunch":false,"chunkSeconds":180}"#
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(decoded.startRecordingAtLaunch)
        XCTAssertEqual(decoded.llm, LLMSettings())
    }

    func testExtractJSONObjectHandlesCodeFencesAndProse() {
        let fenced = """
        好的，这是融合结果：
        ```json
        {"updates":[{"id":42,"text":"今天确认 A-ear 新版本 {v1.2} 上线"}]}
        ```
        请查收。
        """
        let data = LLMClient.extractJSONObject(from: fenced)
        XCTAssertNotNil(data)
        let text = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
        XCTAssertTrue(text.contains("\"id\":42"))
        XCTAssertTrue(text.contains("{v1.2}"))
    }

    func testRefineSegmentsFusesMacAndWatchAndRejectsHallucinatedIDsOrRunawayLength() async throws {
        let runaway = String(repeating: "多", count: 200)
        let responseBody = try chatCompletionJSON("""
        ```json
        {
          "updates": [
            {"id": 10, "text": "今天下午三点在二号会议室对齐 A-ear 发版清单。"},
            {"id": 99999, "text": "幻觉 ID"},
            {"id": 11, "text": "\(runaway)"}
          ]
        }
        ```
        """)
        let transport = MockTransport { _ in (responseBody, 200) }
        let settings = LLMSettings(enabled: true, preset: .deepseek)

        let candidates = [
            LLMClient.OverlapCandidate(
                segmentID: 10,
                startMS: 1_765_072_805_000,
                speaker: "我",
                primaryDevice: "Mac",
                primaryText: "今天下午三点在二号会议室对起一耳发版清单",
                alternatives: [
                    .init(device: "Apple Watch", text: "今天下午三点在二号会议室对齐 A-ear 发版清单"),
                ]
            ),
            LLMClient.OverlapCandidate(
                segmentID: 11,
                startMS: 1_765_072_815_000,
                speaker: nil,
                primaryDevice: "Mac",
                primaryText: "好的没问题"
            ),
        ]

        let refinements = try await LLMClient.refineSegments(
            candidates,
            settings: settings,
            apiKey: "sk-test",
            transport: transport
        )

        XCTAssertEqual(refinements.count, 1)
        XCTAssertEqual(refinements[0].segmentID, 10)
        XCTAssertEqual(refinements[0].refinedText, "今天下午三点在二号会议室对齐 A-ear 发版清单。")

        let sentBody = String(decoding: try XCTUnwrap(transport.requests.first?.httpBody), as: UTF8.self)
        XCTAssertTrue(sentBody.contains("对起一耳发版清单"))
        XCTAssertTrue(sentBody.contains("重叠参考 [Apple Watch]"))
        XCTAssertEqual(transport.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer sk-test")
    }

    func testSummarizeConversationMapsLineNumbersToExactTimestamps() async throws {
        let day = "2026-12-07"
        let start = ms(hour: 10, minute: 0, day: day)
        let seg1 = SegmentRecord(
            id: 101, chunkID: 1, startMS: start + 1_000, endMS: start + 3_000, day: day,
            text: "我们确认一下下周的发版节奏。", speakerID: "spk_self", speakerLabel: "我"
        )
        let seg2 = SegmentRecord(
            id: 102, chunkID: 1, startMS: start + 5_000, endMS: start + 8_000, day: day,
            text: "老张你负责今天把测试环境部署好。", speakerID: "spk_self", speakerLabel: "我"
        )
        let conv = Conversation(startMS: seg1.startMS, endMS: seg2.endMS, segments: [seg1, seg2])

        let responseBody = try chatCompletionJSON("""
        {
          "title": "确认发版节奏与测试部署",
          "summary": "双方确认了发版节奏，并安排老张今日完成测试环境部署。",
          "keyPoints": ["确认下周发版节奏", "今天完成测试环境部署"],
          "actionItems": [
            {"owner": "老张", "task": "今天部署好测试环境", "line": 2},
            {"owner": "", "task": "越界行号也应安全兜底", "line": 99}
          ]
        }
        """)
        let transport = MockTransport { _ in (responseBody, 200) }
        let settings = LLMSettings(enabled: true, preset: .ollama)

        let draft = try await LLMClient.summarizeConversation(
            conv,
            notes: [NoteRecord(createdMS: start + 2_000, day: day, text: "记得检查备份")],
            meetingTitle: "产品周会",
            settings: settings,
            apiKey: nil,
            transport: transport
        )

        XCTAssertEqual(draft.title, "确认发版节奏与测试部署")
        XCTAssertEqual(draft.keyPoints.count, 2)
        XCTAssertEqual(draft.actionItems.count, 2)
        XCTAssertEqual(draft.actionItems[0].owner, "老张")
        XCTAssertEqual(draft.actionItems[0].timeMS, seg2.startMS)
        XCTAssertEqual(draft.actionItems[0].segmentID, 102)
        XCTAssertEqual(draft.actionItems[1].owner, "待定")
        XCTAssertNil(draft.actionItems[1].timeMS)
        XCTAssertNil(draft.actionItems[1].segmentID)
        XCTAssertNil(transport.requests.first?.value(forHTTPHeaderField: "Authorization"))
    }

    func testStoreRefinementAndSummariesIntegrateWithSearchDayExporterAndPythonReader() throws {
        let store = try Store(url: StorageLayout.databaseURL)
        let day = "2026-12-07"
        let tz = TimeZone(secondsFromGMT: 8 * 3600)!
        let start = ms(hour: 14, minute: 0, day: day)

        var chunk = ChunkRecord(
            startMS: start, durationMS: 300_000, day: day,
            filePath: scratch.appendingPathComponent("meeting.caf").path,
            byteCount: 1024, deviceName: "DJI Mic"
        )
        try store.insertChunk(&chunk)

        try store.recordTranscript(
            TranscriptRecord(chunkID: chunk.id, state: .done, engine: "speechTranscriber", finishedMS: 1),
            segments: [
                SegmentRecord(
                    chunkID: chunk.id, startMS: start + 2_000, endMS: start + 6_000, day: day,
                    text: "今天对起一下一耳的上线排期",
                    speakerID: "spk_self", speakerLabel: "我", speakerSource: .auto
                ),
            ]
        )

        let loaded = try store.segments(onDay: day)
        XCTAssertEqual(loaded.count, 1)
        let segID = loaded[0].id

        try store.updateSegmentRefinement(
            segmentID: segID,
            refinedText: "今天对齐一下 A-ear 的上线排期。",
            model: "deepseek-chat"
        )

        let afterRefine = try store.segments(onDay: day)
        XCTAssertEqual(afterRefine[0].text, "今天对起一下一耳的上线排期")
        XCTAssertEqual(afterRefine[0].refinedText, "今天对齐一下 A-ear 的上线排期。")
        XCTAssertEqual(afterRefine[0].displayText, "今天对齐一下 A-ear 的上线排期。")
        XCTAssertTrue(afterRefine[0].isAIRefined)

        // Search must match tokens that appear only in `refinedText`.
        let hits = try store.searchSegments(query: "A-ear")
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits[0].id, segID)

        // Cached conversation summary round-trips cleanly.
        let summaryRecord = ConversationSummaryRecord(
            day: day,
            conversationStartMS: afterRefine[0].startMS,
            conversationEndMS: afterRefine[0].endMS,
            title: "对齐 A-ear 上线排期",
            summary: "确认今天对齐 A-ear 上线排期。",
            keyPoints: ["对齐上线排期"],
            actionItems: [ActionItem(owner: "我", task: "确认上线清单", timeMS: afterRefine[0].startMS, segmentID: segID)],
            model: "deepseek-chat",
            updatedMS: start + 10_000
        )
        try store.upsertConversationSummary(summaryRecord)
        let summaries = try store.conversationSummaries(onDay: day)
        XCTAssertEqual(summaries, [summaryRecord])

        // DayExporter writes `displayText` into markdown & JSON.
        let exportedDay = try XCTUnwrap(DayExporter.syncDay(day, from: store, to: StorageLayout.transcriptsDirectory, nowMS: start + 10_000, timeZone: tz))
        let md = try String(contentsOf: exportedDay.transcriptMarkdown, encoding: .utf8)
        XCTAssertTrue(md.contains("今天对齐一下 A-ear 的上线排期。"))
        let handoff = try JSONDecoder().decode(HandoffTranscript.self, from: Data(contentsOf: exportedDay.transcriptJSON))
        XCTAssertEqual(handoff.conversations[0].sentences[0].text, "今天对齐一下 A-ear 的上线排期。")

        // Exported Python script surfaces `refinedText` as `text` (with `rawText`) and searches it.
        let skillOut = try SkillExporter.export(
            to: scratch.appendingPathComponent("skill/a-ear", isDirectory: true),
            config: .init(dataDirectory: StorageLayout.applicationSupportDirectory)
        )
        let readOut = try runPython(skillOut.readerScript, args: ["read", day, "--json"])
        let readJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(readOut.utf8)) as? [String: Any])
        let convs = try XCTUnwrap(readJSON["conversations"] as? [[String: Any]])
        let sents = try XCTUnwrap(convs[0]["sentences"] as? [[String: Any]])
        XCTAssertEqual(sents[0]["text"] as? String, "今天对齐一下 A-ear 的上线排期。")
        XCTAssertEqual(sents[0]["rawText"] as? String, "今天对起一下一耳的上线排期")

        let searchOut = try runPython(skillOut.readerScript, args: ["search", "A-ear", "--days", "0", "--json"])
        let searchJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(searchOut.utf8)) as? [String: Any])
        XCTAssertEqual(searchJSON["count"] as? Int, 1)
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
