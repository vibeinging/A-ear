import Foundation

/// The index of recordings, briefs and settings, in one SQLite file on the internal disk.
/// Every method is safe to call from any thread; the connection serialises them.
public final class Store: @unchecked Sendable {
    public let url: URL
    let db: SQLiteDatabase

    /// Idempotent, so new tables are added by appending statements here.
    private static let schema = [
        "CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)",
        """
        CREATE TABLE IF NOT EXISTS chunks (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            startMS INTEGER NOT NULL,
            durationMS INTEGER NOT NULL,
            day TEXT NOT NULL,
            filePath TEXT NOT NULL,
            byteCount INTEGER NOT NULL DEFAULT 0,
            deviceName TEXT NOT NULL DEFAULT '',
            droppedFrames INTEGER NOT NULL DEFAULT 0,
            audioState TEXT NOT NULL DEFAULT 'kept',
            origin TEXT NOT NULL DEFAULT 'recorded'
        )
        """,
        "CREATE UNIQUE INDEX IF NOT EXISTS chunks_path ON chunks(filePath)",
        "CREATE INDEX IF NOT EXISTS chunks_day ON chunks(day, startMS)",
        "CREATE INDEX IF NOT EXISTS chunks_audio ON chunks(audioState, startMS)",
        """
        CREATE TABLE IF NOT EXISTS events (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            timeMS INTEGER NOT NULL,
            kind TEXT NOT NULL,
            message TEXT NOT NULL DEFAULT ''
        )
        """,
        "CREATE INDEX IF NOT EXISTS events_time ON events(timeMS)",
        """
        CREATE TABLE IF NOT EXISTS transcripts (
            chunkID INTEGER PRIMARY KEY,
            state TEXT NOT NULL,
            engine TEXT NOT NULL DEFAULT '',
            error TEXT NOT NULL DEFAULT '',
            elapsedMS INTEGER NOT NULL DEFAULT 0,
            finishedMS INTEGER NOT NULL
        )
        """,
        """
        CREATE TABLE IF NOT EXISTS segments (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            chunkID INTEGER NOT NULL,
            startMS INTEGER NOT NULL,
            endMS INTEGER NOT NULL,
            day TEXT NOT NULL,
            text TEXT NOT NULL,
            speakerID TEXT,
            speakerLabel TEXT,
            mergedIntoID INTEGER,
            mergedSources TEXT,
            refinedText TEXT,
            refinedModel TEXT
        )
        """,
        "CREATE INDEX IF NOT EXISTS segments_chunk ON segments(chunkID)",
        "CREATE INDEX IF NOT EXISTS segments_day ON segments(day, startMS)",
        "CREATE INDEX IF NOT EXISTS segments_start ON segments(startMS, id)",
        """
        CREATE TABLE IF NOT EXISTS speakers (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            isSelf INTEGER NOT NULL DEFAULT 0,
            source TEXT NOT NULL DEFAULT 'manual',
            updatedMS INTEGER NOT NULL
        )
        """,
        // One voiceprint per sentence (Float32 little-endian), and which model made it.
        """
        CREATE TABLE IF NOT EXISTS segment_voiceprints (
            segmentID INTEGER PRIMARY KEY,
            vector BLOB NOT NULL,
            speechMS INTEGER NOT NULL,
            model TEXT NOT NULL,
            rmsDB REAL
        )
        """,
        // Sentences the user confirmed as (or as not) a speaker: the voice samples matching uses.
        """
        CREATE TABLE IF NOT EXISTS speaker_samples (
            speakerID TEXT NOT NULL,
            segmentID INTEGER NOT NULL,
            negative INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (speakerID, segmentID)
        )
        """,
        "CREATE INDEX IF NOT EXISTS speaker_samples_segment ON speaker_samples(segmentID)",
        // Voiceprints recorded directly by the user (e.g. "录制我的声音"), independent of transcript segments.
        """
        CREATE TABLE IF NOT EXISTS speaker_enrollments (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            speakerID TEXT NOT NULL,
            vector BLOB NOT NULL,
            speechMS INTEGER NOT NULL,
            model TEXT NOT NULL,
            createdMS INTEGER NOT NULL
        )
        """,
        "CREATE INDEX IF NOT EXISTS speaker_enrollments_speaker ON speaker_enrollments(speakerID)",
        // User-authored quick notes & meeting annotations anchored to wall-clock timestamps.
        """
        CREATE TABLE IF NOT EXISTS notes (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            createdMS INTEGER NOT NULL,
            day TEXT NOT NULL,
            text TEXT NOT NULL,
            conversationStartMS INTEGER
        )
        """,
        "CREATE INDEX IF NOT EXISTS notes_day ON notes(day, createdMS)",
        """
        CREATE TABLE IF NOT EXISTS conversation_summaries (
            day TEXT NOT NULL,
            conversationStartMS INTEGER NOT NULL,
            conversationEndMS INTEGER NOT NULL,
            title TEXT NOT NULL,
            summary TEXT NOT NULL,
            keyPointsJSON TEXT NOT NULL,
            actionItemsJSON TEXT NOT NULL,
            dismissedTasksJSON TEXT NOT NULL DEFAULT '[]',
            model TEXT NOT NULL,
            updatedMS INTEGER NOT NULL,
            PRIMARY KEY (day, conversationStartMS)
        )
        """,
    ]

    private static let chunkColumns = "id, startMS, durationMS, day, filePath, byteCount, deviceName, droppedFrames, audioState, origin"

    public init(url: URL) throws {
        self.url = url
        try StorageLayout.ensureDirectory(url.deletingLastPathComponent())
        db = try SQLiteDatabase(url: url)
        for statement in Self.schema {
            try db.execute(statement)
        }
        try migrate()
    }

    /// Adds columns introduced after the initial schema to existing databases.
    private func migrate() throws {
        let segmentCols = Set(try db.query("PRAGMA table_info(segments)", []) { $0.text(1) })
        if !segmentCols.contains("speakerID") {
            try db.execute("ALTER TABLE segments ADD COLUMN speakerID TEXT")
        }
        if !segmentCols.contains("speakerLabel") {
            try db.execute("ALTER TABLE segments ADD COLUMN speakerLabel TEXT")
        }
        if !segmentCols.contains("speakerSource") {
            try db.execute("ALTER TABLE segments ADD COLUMN speakerSource TEXT")
        }
        if !segmentCols.contains("speakerScore") {
            try db.execute("ALTER TABLE segments ADD COLUMN speakerScore REAL")
        }
        if !segmentCols.contains("mergedIntoID") {
            try db.execute("ALTER TABLE segments ADD COLUMN mergedIntoID INTEGER")
        }
        if !segmentCols.contains("mergedSources") {
            try db.execute("ALTER TABLE segments ADD COLUMN mergedSources TEXT")
        }
        if !segmentCols.contains("refinedText") {
            try db.execute("ALTER TABLE segments ADD COLUMN refinedText TEXT")
        }
        let vpCols = Set(try db.query("PRAGMA table_info(segment_voiceprints)", []) { $0.text(1) })
        if !vpCols.contains("rmsDB") {
            try db.execute("ALTER TABLE segment_voiceprints ADD COLUMN rmsDB REAL")
        }
        if !segmentCols.contains("refinedModel") {
            try db.execute("ALTER TABLE segments ADD COLUMN refinedModel TEXT")
        }
        try db.execute("CREATE INDEX IF NOT EXISTS segments_merged ON segments(mergedIntoID)")
        let summaryCols = Set(try db.query("PRAGMA table_info(conversation_summaries)", []) { $0.text(1) })
        if !summaryCols.contains("dismissedTasksJSON") {
            try db.execute("ALTER TABLE conversation_summaries ADD COLUMN dismissedTasksJSON TEXT NOT NULL DEFAULT '[]'")
        }
    }

    public convenience init() throws {
        try self.init(url: StorageLayout.databaseURL)
    }

    // MARK: - Chunks

    /// Adds a chunk and gives it its id.
    public func insertChunk(_ record: inout ChunkRecord) throws {
        record.filePath = Self.key(record.filePath)
        try db.execute(
            "INSERT INTO chunks (startMS, durationMS, day, filePath, byteCount, deviceName, droppedFrames, audioState, origin) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
            [.integer(record.startMS), .integer(record.durationMS), .text(record.day), .text(record.filePath),
             .integer(record.byteCount), .text(record.deviceName), .integer(record.droppedFrames),
             .text(record.audioState.rawValue), .text(record.origin.rawValue)]
        )
        record.id = db.lastInsertRowID
    }

    public func updateChunk(_ record: ChunkRecord) throws {
        var record = record
        record.filePath = Self.key(record.filePath)
        try db.execute(
            "UPDATE chunks SET startMS = ?, durationMS = ?, day = ?, filePath = ?, byteCount = ?, deviceName = ?, droppedFrames = ?, audioState = ?, origin = ? WHERE id = ?",
            [.integer(record.startMS), .integer(record.durationMS), .text(record.day), .text(record.filePath),
             .integer(record.byteCount), .text(record.deviceName), .integer(record.droppedFrames),
             .text(record.audioState.rawValue), .text(record.origin.rawValue), .integer(record.id)]
        )
    }

    public func chunk(id: Int64) throws -> ChunkRecord? {
        try db.query("SELECT \(Self.chunkColumns) FROM chunks WHERE id = ?", [.integer(id)], Self.read).first
    }

    public func chunk(atPath path: String) throws -> ChunkRecord? {
        try db.query("SELECT \(Self.chunkColumns) FROM chunks WHERE filePath = ?", [.text(Self.key(path))], Self.read).first
    }

    /// One spelling per file: the same folder can be listed as `/var/…` and `/private/var/…`.
    private static func key(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    /// All chunks of a day, whatever became of their audio, oldest first.
    public func chunks(onDay day: String) throws -> [ChunkRecord] {
        try db.query("SELECT \(Self.chunkColumns) FROM chunks WHERE day = ? ORDER BY startMS", [.text(day)], Self.read)
    }

    /// Chunks whose audio is in the given state, oldest first.
    public func chunks(withAudio state: AudioState, limit: Int? = nil) throws -> [ChunkRecord] {
        var sql = "SELECT \(Self.chunkColumns) FROM chunks WHERE audioState = ? ORDER BY startMS"
        if let limit { sql += " LIMIT \(max(0, limit))" }
        return try db.query(sql, [.text(state.rawValue)], Self.read)
    }

    /// Total recorded time of a day in milliseconds, including chunks whose audio is gone.
    public func recordedMS(onDay day: String) throws -> Int64 {
        let rows = try db.query("SELECT COALESCE(SUM(durationMS), 0) FROM chunks WHERE day = ?", [.text(day)]) { $0.integer(0) }
        return rows.first ?? 0
    }

    /// Total covered recording time of a day in milliseconds, merging overlapping intervals
    /// across simultaneous devices (Mac + Watch/iPhone).
    public func coveredRecordedMS(onDay day: String) throws -> Int64 {
        TranscriptMerger.mergedDurationMS(of: try chunks(onDay: day))
    }

    public func chunkCount() throws -> Int {
        let rows = try db.query("SELECT COUNT(*) FROM chunks", []) { $0.integer(0) }
        return Int(rows.first ?? 0)
    }

    private static func read(_ s: SQLiteStatement) -> ChunkRecord {
        ChunkRecord(
            id: s.integer(0),
            startMS: s.integer(1),
            durationMS: s.integer(2),
            day: s.text(3),
            filePath: s.text(4),
            byteCount: s.integer(5),
            deviceName: s.text(6),
            droppedFrames: s.integer(7),
            audioState: AudioState(rawValue: s.text(8)) ?? .kept,
            origin: ChunkOrigin(rawValue: s.text(9)) ?? .recorded
        )
    }

    // MARK: - Events

    public func addEvent(_ kind: EventKind, _ message: String = "", at timeMS: Int64? = nil) throws {
        try db.execute(
            "INSERT INTO events (timeMS, kind, message) VALUES (?, ?, ?)",
            [.integer(timeMS ?? DayTime.nowMS()), .text(kind.rawValue), .text(message)]
        )
    }

    /// The newest events first.
    public func events(limit: Int = 200) throws -> [EventRecord] {
        try db.query("SELECT id, timeMS, kind, message FROM events ORDER BY id DESC LIMIT \(max(0, limit))", []) { s in
            EventRecord(id: s.integer(0), timeMS: s.integer(1), kind: EventKind(rawValue: s.text(2)) ?? .error, message: s.text(3))
        }
    }

    /// Returns indexed event timestamps on `day` where A-ear detected an active local call/meeting.
    public func callDetectionTimestampsMS(onDay day: String, chunks dayChunks: [ChunkRecord]? = nil) throws -> [Int64] {
        let resolvedChunks = try dayChunks ?? chunks(onDay: day)
        guard let minStart = resolvedChunks.map(\.startMS).min(),
              let maxEnd = resolvedChunks.map({ $0.startMS + max($0.durationMS, 0) }).max() else {
            return []
        }
        return try db.query(
            """
            SELECT timeMS FROM events
            WHERE timeMS BETWEEN ? AND ?
              AND (message LIKE '检测到「%」通话%' OR message LIKE '已临时开启线上讲座%')
            ORDER BY timeMS
            """,
            [.integer(minStart - 20_000), .integer(maxEnd + 5_000)]
        ) { s in
            s.integer(0)
        }
    }

    // MARK: - Transcripts

    static let segmentColumns = "id, chunkID, startMS, endMS, day, text, speakerID, speakerLabel, speakerSource, speakerScore, mergedIntoID, mergedSources, refinedText, refinedModel"

    /// Stores how a chunk's transcription ended, together with its sentences. An earlier
    /// attempt at the same chunk is replaced.
    public func recordTranscript(_ transcript: TranscriptRecord, segments: [SegmentRecord]) throws {
        try db.transaction {
            // Unfold any rows previously merged into sentences of the chunk being replaced.
            try db.execute(
                "UPDATE segments SET mergedIntoID = NULL, mergedSources = NULL WHERE mergedIntoID IN (SELECT id FROM segments WHERE chunkID = ?)",
                [.integer(transcript.chunkID)]
            )
            // A chunk transcribed again gets new sentences; their old voiceprints and samples go.
            try db.execute("DELETE FROM segment_voiceprints WHERE segmentID IN (SELECT id FROM segments WHERE chunkID = ?)", [.integer(transcript.chunkID)])
            try db.execute("DELETE FROM speaker_samples WHERE segmentID IN (SELECT id FROM segments WHERE chunkID = ?)", [.integer(transcript.chunkID)])
            try db.execute("DELETE FROM segments WHERE chunkID = ?", [.integer(transcript.chunkID)])
            try db.execute(
                "INSERT OR REPLACE INTO transcripts (chunkID, state, engine, error, elapsedMS, finishedMS) VALUES (?, ?, ?, ?, ?, ?)",
                [.integer(transcript.chunkID), .text(transcript.state.rawValue), .text(transcript.engine),
                 .text(transcript.error), .integer(transcript.elapsedMS), .integer(transcript.finishedMS)]
            )
            for segment in segments {
                try db.execute(
                    "INSERT INTO segments (chunkID, startMS, endMS, day, text, speakerID, speakerLabel, speakerSource, speakerScore, mergedIntoID, mergedSources, refinedText, refinedModel) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                    [.integer(segment.chunkID), .integer(segment.startMS), .integer(segment.endMS),
                     .text(segment.day), .text(segment.text),
                     segment.speakerID.map(SQLValue.text) ?? .null,
                     segment.speakerLabel.map(SQLValue.text) ?? .null,
                     segment.speakerSource.map { SQLValue.text($0.rawValue) } ?? .null,
                     segment.speakerScore.map(SQLValue.real) ?? .null,
                     segment.mergedIntoID.map(SQLValue.integer) ?? .null,
                     segment.mergedSources.map(SQLValue.text) ?? .null,
                     segment.refinedText.map(SQLValue.text) ?? .null,
                     segment.refinedModel.map(SQLValue.text) ?? .null]
                )
            }
        }
    }

    /// Stores provisional live-transcription segments before the offline queue runs.
    /// Leaves `transcripts` untouched so `chunksAwaitingTranscription()` still refines the chunk.
    public func saveDraftSegments(_ segments: [SegmentRecord], forChunkID chunkID: Int64) throws {
        guard !segments.isEmpty else { return }
        try db.transaction {
            let existing = try db.query("SELECT 1 FROM transcripts WHERE chunkID = ? LIMIT 1", [.integer(chunkID)]) { _ in 1 }
            guard existing.isEmpty else { return }
            try db.execute("DELETE FROM segments WHERE chunkID = ?", [.integer(chunkID)])
            for segment in segments {
                try db.execute(
                    "INSERT INTO segments (chunkID, startMS, endMS, day, text, speakerID, speakerLabel, speakerSource, speakerScore, mergedIntoID, mergedSources, refinedText, refinedModel) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                    [.integer(chunkID), .integer(segment.startMS), .integer(segment.endMS),
                     .text(segment.day), .text(segment.text),
                     segment.speakerID.map(SQLValue.text) ?? .null,
                     segment.speakerLabel.map(SQLValue.text) ?? .null,
                     segment.speakerSource.map { SQLValue.text($0.rawValue) } ?? .null,
                     segment.speakerScore.map(SQLValue.real) ?? .null,
                     segment.mergedIntoID.map(SQLValue.integer) ?? .null,
                     segment.mergedSources.map(SQLValue.text) ?? .null,
                     segment.refinedText.map(SQLValue.text) ?? .null,
                     segment.refinedModel.map(SQLValue.text) ?? .null]
                )
            }
        }
    }

    public func latestFailedTranscriptError() throws -> String? {
        try db.query(
            "SELECT error FROM transcripts WHERE state = 'failed' AND error != '' ORDER BY finishedMS DESC LIMIT 1",
            []
        ) { $0.text(0) }.first
    }

    public func transcript(chunkID: Int64) throws -> TranscriptRecord? {
        try db.query("SELECT chunkID, state, engine, error, elapsedMS, finishedMS FROM transcripts WHERE chunkID = ?", [.integer(chunkID)]) {
            Self.readTranscript($0)
        }.first
    }

    /// The transcription state of each of these chunks that has one.
    public func transcripts(chunkIDs: [Int64]) throws -> [Int64: TranscriptRecord] {
        guard !chunkIDs.isEmpty else { return [:] }
        let ids = chunkIDs.map(String.init).joined(separator: ",")
        let rows = try db.query("SELECT chunkID, state, engine, error, elapsedMS, finishedMS FROM transcripts WHERE chunkID IN (\(ids))", []) {
            Self.readTranscript($0)
        }
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.chunkID, $0) })
    }

    /// How many chunks ended in each state.
    public func transcriptCounts() throws -> [TranscriptState: Int] {
        let rows: [(TranscriptState, Int)] = try db.query("SELECT state, COUNT(*) FROM transcripts GROUP BY state", []) { s in
            (TranscriptState(rawValue: s.text(0)) ?? .failed, Int(s.integer(1)))
        }
        var counts: [TranscriptState: Int] = [:]
        for (state, count) in rows { counts[state] = count }
        return counts
    }

    /// The sentences of a day in speaking order, whichever chunk they came from.
    public func segments(onDay day: String, includeMerged: Bool = false) throws -> [SegmentRecord] {
        let mergedFilter = includeMerged ? "" : " AND mergedIntoID IS NULL"
        return try db.query("SELECT \(Self.segmentColumns) FROM segments WHERE day = ?\(mergedFilter) ORDER BY startMS, id", [.text(day)], Self.readSegment)
    }

    /// The sentences of one chunk in speaking order.
    public func segments(chunkID: Int64, includeMerged: Bool = true) throws -> [SegmentRecord] {
        let mergedFilter = includeMerged ? "" : " AND mergedIntoID IS NULL"
        return try db.query("SELECT \(Self.segmentColumns) FROM segments WHERE chunkID = ?\(mergedFilter) ORDER BY startMS, id", [.integer(chunkID)], Self.readSegment)
    }

    /// Sentences from other sources that were folded into `winnerID`.
    public func segments(mergedInto winnerID: Int64) throws -> [SegmentRecord] {
        try db.query("SELECT \(Self.segmentColumns) FROM segments WHERE mergedIntoID = ? ORDER BY startMS, id", [.integer(winnerID)], Self.readSegment)
    }

    /// Chunks whose audio is still there and that have not been transcribed, oldest first.
    public func chunksAwaitingTranscription(limit: Int = 50) throws -> [ChunkRecord] {
        try db.query(
            "SELECT \(Self.chunkColumns) FROM chunks c LEFT JOIN transcripts t ON t.chunkID = c.id WHERE c.audioState = 'kept' AND t.chunkID IS NULL ORDER BY c.startMS LIMIT \(max(0, limit))",
            [], Self.read
        )
    }

    /// Forgets every failed attempt, so their chunks are transcribed again. Returns how many.
    @discardableResult
    public func retryFailedTranscripts() throws -> Int {
        try db.execute("DELETE FROM transcripts WHERE state = 'failed'", [])
        return db.changes
    }

    /// The chunks with audio that have never been attempted yet (excludes `.failed`).
    public func untranscribedChunkCount() throws -> Int {
        let rows = try db.query(
            "SELECT COUNT(*) FROM chunks c LEFT JOIN transcripts t ON t.chunkID = c.id WHERE c.audioState = 'kept' AND t.chunkID IS NULL",
            []
        ) { $0.integer(0) }
        return Int(rows.first ?? 0)
    }

    /// The chunks with audio that have not been transcribed or whose attempt failed.
    public func chunksWithoutTranscript() throws -> Int {
        let rows = try db.query(
            "SELECT COUNT(*) FROM chunks c LEFT JOIN transcripts t ON t.chunkID = c.id WHERE c.audioState = 'kept' AND (t.chunkID IS NULL OR t.state = 'failed')",
            []
        ) { $0.integer(0) }
        return Int(rows.first ?? 0)
    }

    /// Distinct days that have at least one transcribed sentence, newest first.
    public func transcribedDays() throws -> [String] {
        try db.query("SELECT DISTINCT day FROM segments WHERE mergedIntoID IS NULL ORDER BY day DESC", []) { $0.text(0) }
    }

    /// Per-day rollup across both chunks and transcribed segments, newest first.
    public func daySummaries(limit: Int = 60) throws -> [DaySummary] {
        let clamped = max(0, limit)
        guard clamped > 0 else { return [] }
        let sql = """
        WITH recent_days AS (
            SELECT day FROM (
                SELECT DISTINCT day FROM chunks
                UNION
                SELECT DISTINCT day FROM segments
            )
            ORDER BY day DESC
            LIMIT \(clamped)
        )
        SELECT d.day,
               (SELECT COUNT(*) FROM chunks c WHERE c.day = d.day),
               (SELECT COUNT(*) FROM segments s WHERE s.day = d.day AND s.mergedIntoID IS NULL)
        FROM recent_days d
        ORDER BY d.day DESC
        """
        var summaries = try db.query(sql, []) { s in
            DaySummary(
                day: s.text(0),
                recordedMS: 0,
                chunkCount: Int(s.integer(1)),
                sentenceCount: Int(s.integer(2))
            )
        }
        for i in summaries.indices where summaries[i].chunkCount > 0 {
            summaries[i].recordedMS = try coveredRecordedMS(onDay: summaries[i].day)
        }
        return summaries
    }

    /// Full-text search over transcribed segments, newest first.
    /// Splits whitespace-separated keywords using AND semantics so multi-word queries match non-adjacent terms.
    public func searchSegments(
        query: String,
        sinceDay: String? = nil,
        speakerID: String? = nil,
        limit: Int = 100
    ) throws -> [SegmentRecord] {
        let tokens = Self.searchTokens(from: query)
        guard !tokens.isEmpty else { return [] }
        var conditions = ["mergedIntoID IS NULL"]
        var values: [SQLValue] = []
        for token in tokens {
            let escaped = token
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
            conditions.append("(text LIKE ? ESCAPE '\\' OR COALESCE(refinedText, '') LIKE ? ESCAPE '\\')")
            values.append(.text("%\(escaped)%"))
            values.append(.text("%\(escaped)%"))
        }
        if let sinceDay, !sinceDay.isEmpty {
            conditions.append("day >= ?")
            values.append(.text(sinceDay))
        }
        if let speakerID, !speakerID.isEmpty {
            conditions.append("speakerID = ?")
            values.append(.text(speakerID))
        }
        let sql = "SELECT \(Self.segmentColumns) FROM segments WHERE \(conditions.joined(separator: " AND ")) ORDER BY startMS DESC, id DESC LIMIT \(max(0, limit))"
        return try db.query(sql, values, Self.readSegment)
    }

    /// Unified cross-entity search across AI summaries, action items / manual todos, quick notes,
    /// and transcript segments. When `speakerID` is set, restricts results to segments spoken by that speaker.
    public func searchAll(
        query: String,
        sinceDay: String? = nil,
        speakerID: String? = nil,
        limit: Int = 120
    ) throws -> [GlobalSearchHit] {
        let tokens = Self.searchTokens(from: query)
        guard !tokens.isEmpty, limit > 0 else { return [] }

        func matchesAll(_ text: String) -> Bool {
            tokens.allSatisfy { text.localizedCaseInsensitiveContains($0) }
        }

        var structuredHits: [GlobalSearchHit] = []
        if speakerID == nil || speakerID?.isEmpty == true {
            var daySegmentsCache: [String: [SegmentRecord]] = [:]
            let summaries = try recentConversationSummaries(limitDays: 0)
            for record in summaries {
                if let sinceDay, !sinceDay.isEmpty, record.day < sinceDay { continue }
                let combinedSummary = ([record.title, record.summary] + record.keyPoints).joined(separator: "\n")
                if matchesAll(combinedSummary) {
                    let matchingPoint = record.keyPoints.first(where: { kp in tokens.contains(where: { kp.localizedCaseInsensitiveContains($0) }) })
                    let snippet: String
                    if !record.summary.isEmpty {
                        if let pt = matchingPoint, !tokens.allSatisfy({ record.summary.localizedCaseInsensitiveContains($0) || record.title.localizedCaseInsensitiveContains($0) }) {
                            snippet = "\(record.summary) · \(pt)"
                        } else {
                            snippet = record.summary
                        }
                    } else {
                        snippet = record.keyPoints.joined(separator: " · ")
                    }
                    structuredHits.append(GlobalSearchHit(
                        id: "sum-\(record.day)-\(record.conversationStartMS)",
                        kind: .summary,
                        day: record.day,
                        timeMS: record.conversationStartMS,
                        conversationStartMS: record.conversationStartMS,
                        title: record.title,
                        snippet: snippet
                    ))
                }

                for item in record.actionItems {
                    let todoHaystack = "\(item.owner) \(item.task) \(record.title)"
                    guard matchesAll(todoHaystack) else { continue }
                    var matchedSeg: SegmentRecord?
                    if let segID = item.segmentID {
                        let daySegs: [SegmentRecord]
                        if let cached = daySegmentsCache[record.day] {
                            daySegs = cached
                        } else {
                            daySegs = (try? segments(onDay: record.day)) ?? []
                            daySegmentsCache[record.day] = daySegs
                        }
                        matchedSeg = daySegs.first { $0.id == segID }
                    }
                    let label = (item.owner.isEmpty || item.owner == "待定") ? item.task : "[\(item.owner)] \(item.task)"
                    structuredHits.append(GlobalSearchHit(
                        id: "todo-\(record.day)-\(record.conversationStartMS)-\(item.id)",
                        kind: .todo,
                        day: record.day,
                        timeMS: item.timeMS ?? record.conversationStartMS,
                        conversationStartMS: record.conversationStartMS,
                        segment: matchedSeg,
                        title: record.title,
                        snippet: label
                    ))
                }
            }

            let manual = try manualTodos()
            for item in manual {
                if let sinceDay, !sinceDay.isEmpty, item.day < sinceDay { continue }
                guard matchesAll("\(item.owner) \(item.task)") else { continue }
                let label = (item.owner.isEmpty || item.owner == "待定") ? item.task : "[\(item.owner)] \(item.task)"
                structuredHits.append(GlobalSearchHit(
                    id: "mtodo-\(item.id)",
                    kind: .todo,
                    day: item.day,
                    timeMS: item.createdMS,
                    title: "手动待办",
                    snippet: label
                ))
            }

            let notesSQL: String
            let noteValues: [SQLValue]
            if let sinceDay, !sinceDay.isEmpty {
                notesSQL = "SELECT id, createdMS, day, text, conversationStartMS FROM notes WHERE day >= ? ORDER BY createdMS DESC LIMIT 300"
                noteValues = [.text(sinceDay)]
            } else {
                notesSQL = "SELECT id, createdMS, day, text, conversationStartMS FROM notes ORDER BY createdMS DESC LIMIT 300"
                noteValues = []
            }
            let notesRows = try db.query(notesSQL, noteValues) { s in
                NoteRecord(
                    id: s.integer(0),
                    createdMS: s.integer(1),
                    day: s.text(2),
                    text: s.text(3),
                    conversationStartMS: s.isNull(4) ? nil : s.integer(4)
                )
            }
            for note in notesRows where matchesAll(note.text) {
                structuredHits.append(GlobalSearchHit(
                    id: "note-\(note.id)",
                    kind: .note,
                    day: note.day,
                    timeMS: note.createdMS,
                    conversationStartMS: note.conversationStartMS,
                    title: "我的速记",
                    snippet: note.text
                ))
            }
        }

        structuredHits.sort { $0.timeMS > $1.timeMS }
        let cappedStructured = Array(structuredHits.prefix(min(30, limit)))
        let remaining = max(0, limit - cappedStructured.count)
        let segHits: [GlobalSearchHit] = remaining > 0
            ? try searchSegments(query: query, sinceDay: sinceDay, speakerID: speakerID, limit: remaining).map { seg in
                GlobalSearchHit(
                    id: "seg-\(seg.id)",
                    kind: .segment,
                    day: seg.day,
                    timeMS: seg.startMS,
                    segment: seg,
                    speakerID: seg.speakerID,
                    speakerLabel: seg.displaySpeaker,
                    title: "",
                    snippet: seg.displayText
                )
            }
            : []

        return cappedStructured + segHits
    }

    private static func searchTokens(from query: String) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return Array(trimmed.split(whereSeparator: \.isWhitespace).prefix(6).map(String.init))
    }

    /// Prunes excess diagnostic event logs and ancient expired empty/silent chunks (0 segments)
    /// to keep the database compact across multi-year daily usage. Never touches chunks with segments.
    @discardableResult
    public func pruneHistoricalMetadata(
        maxEvents: Int = 2_000,
        emptyChunksBeforeDay: String
    ) throws -> (eventsDeleted: Int, emptyChunksDeleted: Int) {
        var eventsDeleted = 0
        var emptyChunksDeleted = 0
        try db.transaction {
            if maxEvents > 0 {
                try db.execute(
                    "DELETE FROM events WHERE id NOT IN (SELECT id FROM events ORDER BY id DESC LIMIT ?)",
                    [.integer(Int64(maxEvents))]
                )
                eventsDeleted = db.changes
            }
            if !emptyChunksBeforeDay.isEmpty {
                try db.execute(
                    """
                    DELETE FROM transcripts
                    WHERE state = 'empty'
                      AND chunkID IN (
                          SELECT c.id FROM chunks c
                          LEFT JOIN segments s ON s.chunkID = c.id
                          WHERE c.audioState <> 'kept' AND c.day < ? AND s.id IS NULL
                      )
                    """,
                    [.text(emptyChunksBeforeDay)]
                )
                try db.execute(
                    """
                    DELETE FROM chunks
                    WHERE audioState <> 'kept'
                      AND day < ?
                      AND NOT EXISTS (SELECT 1 FROM segments s WHERE s.chunkID = chunks.id)
                      AND NOT EXISTS (SELECT 1 FROM transcripts t WHERE t.chunkID = chunks.id)
                    """,
                    [.text(emptyChunksBeforeDay)]
                )
                emptyChunksDeleted = db.changes
            }
        }
        return (eventsDeleted, emptyChunksDeleted)
    }

    /// Most recent `limit` sentences in speaking order (oldest of the batch first).
    public func recentSegments(limit: Int = 5) throws -> [SegmentRecord] {
        let rows = try db.query(
            "SELECT \(Self.segmentColumns) FROM segments WHERE mergedIntoID IS NULL ORDER BY startMS DESC, id DESC LIMIT \(max(0, limit))",
            [],
            Self.readSegment
        )
        return rows.reversed()
    }

    /// All sentences starting at or after `sinceMS`, in speaking order.
    public func segments(sinceMS: Int64, includeMerged: Bool = false) throws -> [SegmentRecord] {
        let mergedFilter = includeMerged ? "" : " AND mergedIntoID IS NULL"
        return try db.query(
            "SELECT \(Self.segmentColumns) FROM segments WHERE startMS >= ?\(mergedFilter) ORDER BY startMS, id",
            [.integer(sinceMS)],
            Self.readSegment
        )
    }

    /// Recomputes multi-source transcript merging for `day` non-destructively inside a transaction.
    @discardableResult
    public func reconcileOverlappingSegments(
        onDay day: String,
        settings: TranscriptMerger.Settings = .standard
    ) throws -> TranscriptMerger.Plan {
        var computedPlan = TranscriptMerger.Plan(
            canonicalSegments: [],
            mergedInto: [:],
            inheritedSpeakers: [],
            mergedSourceTiers: [:]
        )
        try db.transaction {
            let allSegments = try segments(onDay: day, includeMerged: true)
                .filter { $0.mergedIntoID != SegmentRecord.suppressedCrosstalkSentinelID }
            let dayChunks = try chunks(onDay: day)
            let callEvents = (try? callDetectionTimestampsMS(onDay: day, chunks: dayChunks)) ?? []
            let plan = TranscriptMerger.plan(
                segments: allSegments,
                chunks: dayChunks,
                settings: settings,
                callEventTimesMS: callEvents
            )
            computedPlan = plan

            try db.execute(
                "UPDATE segments SET mergedIntoID = NULL, mergedSources = NULL WHERE day = ? AND COALESCE(mergedIntoID, 0) >= 0",
                [.text(day)]
            )
            for (foldedID, winnerID) in plan.mergedInto {
                try db.execute(
                    "UPDATE segments SET mergedIntoID = ? WHERE id = ?",
                    [.integer(winnerID), .integer(foldedID)]
                )
            }
            for (winnerID, tiers) in plan.mergedSourceTiers where tiers.count >= 2 {
                try db.execute(
                    "UPDATE segments SET mergedSources = ? WHERE id = ?",
                    [.text(RecordingSourceTier.encodeCSV(tiers)), .integer(winnerID)]
                )
            }
            for inh in plan.inheritedSpeakers {
                try db.execute(
                    """
                    UPDATE segments
                    SET speakerID = ?, speakerLabel = ?, speakerSource = ?, speakerScore = ?
                    WHERE id = ? AND (speakerID IS NULL OR speakerSource = 'suggested')
                    """,
                    [
                        inh.speakerID.map(SQLValue.text) ?? .null,
                        inh.speakerLabel.map(SQLValue.text) ?? .null,
                        inh.speakerSource.map { SQLValue.text($0.rawValue) } ?? .null,
                        inh.speakerScore.map(SQLValue.real) ?? .null,
                        .integer(inh.segmentID),
                    ]
                )
            }
        }
        return computedPlan
    }

    /// Non-destructively updates which dual-track Left-channel utterances on `day` are hidden
    /// as office ambient crosstalk (`mergedIntoID = -1`), restoring any rows no longer suppressed.
    public func setDualTrackCrosstalkSuppression(onDay day: String, suppressedIDs: Set<Int64>) throws {
        try db.transaction {
            try db.execute(
                "UPDATE segments SET mergedIntoID = NULL WHERE day = ? AND mergedIntoID = ?",
                [.text(day), .integer(SegmentRecord.suppressedCrosstalkSentinelID)]
            )
            for id in suppressedIDs {
                try db.execute(
                    "UPDATE segments SET mergedIntoID = ? WHERE id = ? AND day = ?",
                    [.integer(SegmentRecord.suppressedCrosstalkSentinelID), .integer(id), .text(day)]
                )
            }
        }
    }

    /// Recomputes multi-source transcript merging across all days that have segments.
    @discardableResult
    public func reconcileAllOverlappingDays(settings: TranscriptMerger.Settings = .standard) throws -> Int {
        var total = 0
        for day in try segmentDays() {
            total += try reconcileOverlappingSegments(onDay: day, settings: settings).foldedCount
        }
        return total
    }

    /// Updates the speaker assignment of one sentence (used by future local/online diarization or user edits).
    public func updateSegmentSpeaker(
        segmentID: Int64, speakerID: String?, speakerLabel: String?, source: LabelSource? = .manual, score: Double? = nil
    ) throws {
        try db.execute(
            "UPDATE segments SET speakerID = ?, speakerLabel = ?, speakerSource = ?, speakerScore = ? WHERE id = ?",
            [speakerID.map(SQLValue.text) ?? .null, speakerLabel.map(SQLValue.text) ?? .null,
             (speakerID == nil ? nil : source).map { SQLValue.text($0.rawValue) } ?? .null,
             (speakerID == nil ? nil : score).map(SQLValue.real) ?? .null,
             .integer(segmentID)]
        )
    }

    /// Stores or clears LLM-refined text while keeping the raw ASR `text` untouched.
    public func updateSegmentRefinement(segmentID: Int64, refinedText: String?, model: String?) throws {
        try db.execute(
            "UPDATE segments SET refinedText = ?, refinedModel = ? WHERE id = ?",
            [
                refinedText.map(SQLValue.text) ?? .null,
                model.map(SQLValue.text) ?? .null,
                .integer(segmentID),
            ]
        )
    }

    /// Renames a speaker across the profile table and all segments assigned to that speaker.
    public func renameSpeaker(id: String, name: String, updatedMS: Int64 = DayTime.nowMS()) throws {
        try db.transaction {
            try db.execute("UPDATE speakers SET name = ?, updatedMS = ? WHERE id = ?", [.text(name), .integer(updatedMS), .text(id)])
            try db.execute("UPDATE segments SET speakerLabel = ? WHERE speakerID = ?", [.text(name), .text(id)])
        }
    }

    public func deleteSpeaker(id: String) throws {
        try db.transaction {
            try db.execute("DELETE FROM speakers WHERE id = ?", [.text(id)])
            try db.execute("DELETE FROM speaker_samples WHERE speakerID = ?", [.text(id)])
            try db.execute("DELETE FROM speaker_enrollments WHERE speakerID = ?", [.text(id)])
            try db.execute(
                "UPDATE segments SET speakerID = NULL, speakerLabel = NULL, speakerSource = NULL, speakerScore = NULL WHERE speakerID = ?",
                [.text(id)]
            )
        }
    }

    // MARK: - Speakers

    public func upsertSpeaker(_ speaker: SpeakerRecord) throws {
        try db.execute(
            """
            INSERT INTO speakers (id, name, isSelf, source, updatedMS)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET name = excluded.name, isSelf = excluded.isSelf,
                source = excluded.source, updatedMS = excluded.updatedMS
            """,
            [.text(speaker.id), .text(speaker.name), .integer(speaker.isSelf ? 1 : 0),
             .text(speaker.source.rawValue), .integer(speaker.updatedMS)]
        )
    }

    public func speakers() throws -> [SpeakerRecord] {
        try db.query("SELECT id, name, isSelf, source, updatedMS FROM speakers ORDER BY isSelf DESC, name", []) { s in
            SpeakerRecord(
                id: s.text(0),
                name: s.text(1),
                isSelf: s.integer(2) != 0,
                source: SpeakerSource(rawValue: s.text(3)) ?? .manual,
                updatedMS: s.integer(4)
            )
        }
    }

    private static func readTranscript(_ s: SQLiteStatement) -> TranscriptRecord {
        TranscriptRecord(
            chunkID: s.integer(0),
            state: TranscriptState(rawValue: s.text(1)) ?? .failed,
            engine: s.text(2),
            error: s.text(3),
            elapsedMS: s.integer(4),
            finishedMS: s.integer(5)
        )
    }

    static func readSegment(_ s: SQLiteStatement) -> SegmentRecord {
        SegmentRecord(
            id: s.integer(0),
            chunkID: s.integer(1),
            startMS: s.integer(2),
            endMS: s.integer(3),
            day: s.text(4),
            text: s.text(5),
            speakerID: s.isNull(6) ? nil : s.text(6),
            speakerLabel: s.isNull(7) ? nil : s.text(7),
            speakerSource: s.isNull(8) ? nil : LabelSource(rawValue: s.text(8)),
            speakerScore: s.isNull(9) ? nil : s.real(9),
            mergedIntoID: s.isNull(10) ? nil : s.integer(10),
            mergedSources: s.isNull(11) ? nil : s.text(11),
            refinedText: s.isNull(12) ? nil : s.text(12),
            refinedModel: s.isNull(13) ? nil : s.text(13)
        )
    }

    // MARK: - Settings

    /// A stored value, nil when there is none or it cannot be read.
    public func value<T: Decodable>(_ key: String, as type: T.Type = T.self) -> T? {
        guard let json = (try? db.query("SELECT value FROM meta WHERE key = ?", [.text(key)]) { $0.text(0) })?.first else { return nil }
        return try? JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    public func setValue<T: Encodable>(_ key: String, _ value: T) throws {
        let data = try JSONEncoder().encode(value)
        try db.execute(
            "INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            [.text(key), .text(String(decoding: data, as: UTF8.self))]
        )
    }

    public func removeValue(_ key: String) throws {
        try db.execute("DELETE FROM meta WHERE key = ?", [.text(key)])
    }

    /// Runs `body` as one transaction; nothing is kept when it throws.
    public func transaction(_ body: () throws -> Void) throws {
        try db.transaction(body)
    }
}
