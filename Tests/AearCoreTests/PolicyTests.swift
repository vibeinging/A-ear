import XCTest
@testable import AearCore

final class StorageLocationTests: AearTestCase {
    private var external: URL {
        scratch.appendingPathComponent("External", isDirectory: true)
    }

    func testCustomFolderResolvesToItsFolder() throws {
        try StorageLayout.ensureDirectory(external)
        let location = try StorageLocation.folder(url: external)
        XCTAssertEqual(location.resolve()?.resolvingSymlinksInPath().path, external.resolvingSymlinksInPath().path)

        // A location survives being stored as JSON, as settings are.
        let data = try JSONEncoder().encode(location)
        let restored = try JSONDecoder().decode(StorageLocation.self, from: data)
        XCTAssertEqual(restored, location)
    }

    func testLegacyCodableFormatsStillDecode() throws {
        let internalDecoded = try JSONDecoder().decode(StorageLocation.self, from: Data(#"{"internalDisk":{}}"#.utf8))
        XCTAssertEqual(internalDecoded, .defaultFolder)

        let sample = Data("abc".utf8).base64EncodedString()
        let externalDecoded = try JSONDecoder().decode(StorageLocation.self, from: Data(#"{"external":{"bookmark":"\#(sample)"}}"#.utf8))
        XCTAssertEqual(externalDecoded, .folder(bookmark: Data("abc".utf8)))
    }

    func testDefaultFolderNeedsNoFolder() {
        XCTAssertEqual(StorageLocation.defaultFolder.resolve(), StorageLayout.defaultRecordingsDirectory)
    }

    func testReadOnlyFolderIsRejected() throws {
        try StorageLayout.ensureDirectory(external)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: external.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: external.path) }

        XCTAssertThrowsError(try StorageLocation.folder(url: external)) { error in
            XCTAssertEqual(error as? StorageLocation.Failure, .cannotWrite)
        }
        let file = try writeFile(scratch.appendingPathComponent("notes.txt"), bytes: 3)
        XCTAssertThrowsError(try StorageLocation.folder(url: file)) { error in
            XCTAssertEqual(error as? StorageLocation.Failure, .notDirectory)
        }
        XCTAssertThrowsError(try StorageLocation.folder(url: scratch.appendingPathComponent("missing"))) { error in
            XCTAssertEqual(error as? StorageLocation.Failure, .notDirectory)
        }
    }

    func testBookmarkToAVanishedFolderIsNotUsable() throws {
        try StorageLayout.ensureDirectory(external)
        let location = try StorageLocation.folder(url: external)
        try FileManager.default.removeItem(at: external)

        // The folder may still resolve — the drive being unplugged is the same case — but
        // it must not look present.
        let resolved = location.resolve()
        XCTAssertTrue(resolved == nil || !RealVolumeProbing().directoryExists(resolved!))
    }
}

final class PolicyTests: AearTestCase {
    func testDiskGuardLevels() {
        let guard_ = DiskGuard(lowBytes: 5_000, criticalBytes: 1_000)
        XCTAssertEqual(guard_.level(freeBytes: nil), .ok)
        XCTAssertEqual(guard_.level(freeBytes: 100_000), .ok)
        XCTAssertEqual(guard_.level(freeBytes: 5_000), .ok)
        XCTAssertEqual(guard_.level(freeBytes: 4_999), .low)
        XCTAssertEqual(guard_.level(freeBytes: 1_000), .low)
        XCTAssertEqual(guard_.level(freeBytes: 999), .critical)
        XCTAssertEqual(DiskGuard(lowBytes: 10, criticalBytes: 50).criticalBytes, 10)
    }

    func testRetentionCountsToday() {
        let policy = RetentionPolicy(days: 30)
        XCTAssertEqual(policy.firstKeptDay(today: "2026-12-04"), "2026-11-05")
        XCTAssertFalse(policy.isExpired(day: "2026-11-05", today: "2026-12-04"))
        XCTAssertTrue(policy.isExpired(day: "2026-11-04", today: "2026-12-04"))
        XCTAssertEqual(policy.label(), "30 天")

        let oneDay = RetentionPolicy(days: 1)
        XCTAssertFalse(oneDay.isExpired(day: "2026-12-04", today: "2026-12-04"))
        XCTAssertTrue(oneDay.isExpired(day: "2026-12-03", today: "2026-12-04"))
    }

    func testRetentionCrossesAYearBoundary() {
        let policy = RetentionPolicy(days: 7)
        XCTAssertEqual(policy.firstKeptDay(today: "2027-01-03"), "2026-12-28")
        XCTAssertTrue(policy.isExpired(day: "2026-12-27", today: "2027-01-03"))
    }

    func testForeverKeepsEverything() throws {
        let policy = RetentionPolicy(days: nil)
        XCTAssertNil(policy.firstKeptDay(today: "2026-12-04"))
        XCTAssertFalse(policy.isExpired(day: "1970-01-01", today: "2026-12-04"))
        XCTAssertEqual(policy.label(), "永久")
        // A corrupted setting must not delete anything either.
        let corrupted = try JSONDecoder().decode(RetentionPolicy.self, from: Data("{\"days\":0}".utf8))
        XCTAssertNil(corrupted.firstKeptDay(today: "2026-12-04"))
    }

    func testDayOrdinalsCountCalendarDays() {
        XCTAssertEqual(DayTime.dayOrdinal("1970-01-01"), 0)
        XCTAssertEqual(DayTime.dayOrdinal("2026-12-04"), DayTime.dayOrdinal("2026-11-05")! + 29)
        XCTAssertEqual(DayTime.day(fromOrdinal: DayTime.dayOrdinal("2026-12-04")!), "2026-12-04")
        XCTAssertNil(DayTime.dayOrdinal("12-04"))
        XCTAssertNil(DayTime.dayOrdinal("2026-13-01"))
    }

    func testDayStartIsLocalMidnight() {
        let zone = TimeZone(identifier: "Asia/Shanghai")!
        // 2026-12-04 00:00 in Shanghai is 2026-12-03 16:00 UTC.
        XCTAssertEqual(DayTime.dayStartMS(forDay: "2026-12-04", timeZone: zone), 1_796_313_600_000)
        XCTAssertEqual(DayTime.dayKey(forMS: 1_796_313_600_000, timeZone: zone), "2026-12-04")
        XCTAssertEqual(DayTime.dayKey(forMS: 1_796_313_599_999, timeZone: zone), "2026-12-03")
    }

    func testChunkFileNameGivesTheStartInstant() {
        let zone = TimeZone(identifier: "Asia/Shanghai")!
        let folder = StorageLayout.dayDirectory(root: scratch, day: "2026-12-04")
        let start = DayTime.dayStartMS(forDay: "2026-12-04", timeZone: zone)!
        XCTAssertEqual(ChunkFileName.startMS(forFile: folder.appendingPathComponent("143005.caf")), start + 52_205_000)
        XCTAssertEqual(ChunkFileName.startMS(forFile: folder.appendingPathComponent("143005-2.caf")), start + 52_205_000)
        XCTAssertEqual(ChunkFileName.startMS(forFile: folder.appendingPathComponent("143005.pcm.caf")), start + 52_205_000)
        XCTAssertEqual(ChunkFileName.startMS(forFile: folder.appendingPathComponent("000000.caf")), start)
        XCTAssertNil(ChunkFileName.startMS(forFile: folder.appendingPathComponent("246000.caf")))
        XCTAssertNil(ChunkFileName.startMS(forFile: folder.appendingPathComponent("1430.caf")))
        XCTAssertNil(ChunkFileName.startMS(forFile: scratch.appendingPathComponent("143005.caf")))
        XCTAssertNil(ChunkFileName.startMS(forFile: StorageLayout.dayDirectory(root: scratch, day: "yesterday").appendingPathComponent("143005.caf")))
    }

    func testStemAndFileNameAgree() {
        let start = ms(hour: 14, minute: 30) + 5_000
        let name = "\(DayTime.chunkFileStem(forMS: start)).caf"
        let folder = StorageLayout.dayDirectory(root: scratch, day: DayTime.dayKey(forMS: start))
        XCTAssertEqual(ChunkFileName.startMS(forFile: folder.appendingPathComponent(name)), start - start % 1000)
    }

    func testByteSizesReadNaturally() {
        XCTAssertEqual(ByteSize.string(Int64.gibibyte), "1 GB")
        XCTAssertEqual(ByteSize.string(1_500 * .kibibyte), "1.5 MB")
        XCTAssertEqual(ByteSize.string(512 * .kibibyte), "512 KB")
        XCTAssertEqual(ByteSize.string(3 * .gibibyte), "3 GB")
        XCTAssertEqual(ByteSize.string(0), "0 B")
    }

    func testNoiseSnippetClassification() {
        func seg(_ text: String, speaker: String? = nil) -> SegmentRecord {
            SegmentRecord(chunkID: 1, startMS: 1000, endMS: 2000, day: "2026-12-09", text: text, speakerLabel: speaker)
        }

        let tiny = Conversation(startMS: 1000, endMS: 4000, segments: [seg("我"), seg("是。"), seg("住")])
        XCTAssertTrue(tiny.isNoiseSnippet(hasSummary: false, hasMeeting: false, hasNotes: false, isAmbientBystander: false))
        XCTAssertFalse(tiny.isNoiseSnippet(hasSummary: true, hasMeeting: false, hasNotes: false, isAmbientBystander: false))
        XCTAssertFalse(tiny.isNoiseSnippet(hasSummary: false, hasMeeting: true, hasNotes: false, isAmbientBystander: false))
        XCTAssertFalse(tiny.isNoiseSnippet(hasSummary: false, hasMeeting: false, hasNotes: true, isAmbientBystander: false))

        let dualCall = Conversation(startMS: 1000, endMS: 4000, segments: [seg("喂，在吗", speaker: "对方")])
        XCTAssertTrue(dualCall.isDualTrackCall)
        XCTAssertFalse(dualCall.isNoiseSnippet(hasSummary: false, hasMeeting: false, hasNotes: false, isAmbientBystander: true))

        let longThought = Conversation(startMS: 1000, endMS: 10_000, segments: [seg("下周三前把新版本的性能压测报告发给王老师确认一下进度")])
        XCTAssertFalse(longThought.isNoiseSnippet(hasSummary: false, hasMeeting: false, hasNotes: false, isAmbientBystander: false))
        XCTAssertTrue(longThought.isNoiseSnippet(hasSummary: false, hasMeeting: false, hasNotes: false, isAmbientBystander: true))

        // Local call/meeting fallback (e.g. external speakerphone without voiceprint match) always wins over ambient bystander.
        let monoMeeting = Conversation(
            startMS: 1000,
            endMS: 300_000,
            segments: [
                seg("我们现在分布式在十个节点并行去跑，秒级以内可以返回结果。"),
                seg("单机百万级到一亿规模下，GPU 加速对离线构建性能提升明显。"),
                seg("异地多中心方案已经配好，下周可以拉通测试。"),
                seg("好的，那先按千万级数据规模准备环境。")
            ]
        )
        XCTAssertFalse(
            monoMeeting.isNoiseSnippet(
                hasSummary: false,
                hasMeeting: false,
                hasNotes: false,
                isAmbientBystander: true,
                isLocalCallOrMeeting: true
            )
        )

        // 1-word accidental test clip ("你好。") stays tucked in snippets.
        let oneWordTest = Conversation(startMS: 500_000, endMS: 508_000, segments: [seg("你好。")])
        XCTAssertTrue(
            oneWordTest.isNoiseSnippet(
                hasSummary: false,
                hasMeeting: false,
                hasNotes: false,
                isAmbientBystander: false,
                isLocalCallOrMeeting: true
            )
        )
    }

    func testLocalMeetingDeviceMarkersAndCallEventCorrelation() {
        XCTAssertTrue(ConversationGrouper.isLocalMeetingDeviceName("MN108(0.0.3) + 系统音频"))
        XCTAssertTrue(ConversationGrouper.isLocalMeetingDeviceName("MN108(0.0.3) · 通话/会议"))
        XCTAssertTrue(ConversationGrouper.isLocalMeetingDeviceName("MacBook Pro 麦克风 · 腾讯会议"))
        XCTAssertTrue(ConversationGrouper.isLocalMeetingDeviceName("TRTC Audio Device"))
        XCTAssertFalse(ConversationGrouper.isLocalMeetingDeviceName("MN108(0.0.3)"))
        XCTAssertFalse(ConversationGrouper.isLocalMeetingDeviceName("Apple Watch"))

        let t0: Int64 = 1_798_014_793_356
        let c1 = ChunkRecord(id: 1868, startMS: t0, durationMS: 302_836, day: "2026-12-23", filePath: "/tmp/1.caf", byteCount: 100, deviceName: "MN108(0.0.3)")
        let c2 = ChunkRecord(id: 1869, startMS: t0 + 302_839, durationMS: 300_000, day: "2026-12-23", filePath: "/tmp/2.caf", byteCount: 100, deviceName: "MN108(0.0.3)")
        let laterAmbient = ChunkRecord(id: 1899, startMS: t0 + 900_000, durationMS: 60_000, day: "2026-12-23", filePath: "/tmp/3.caf", byteCount: 100, deviceName: "MN108(0.0.3)")

        let inferred = ConversationGrouper.inferCallChunkIDs(
            segments: [],
            chunks: [c1, c2, laterAmbient],
            callEventTimesMS: [t0 - 53]
        )
        XCTAssertEqual(inferred, [1868, 1869])
    }
}
