import Foundation

/// A voiceprint the user confirmed as (or as not) belonging to a speaker.
public struct SpeakerSample: Equatable, Sendable {
    public var speakerID: String
    public var segmentID: Int64
    public var negative: Bool
    public var vector: [Float]

    public init(speakerID: String, segmentID: Int64, negative: Bool, vector: [Float]) {
        self.speakerID = speakerID
        self.segmentID = segmentID
        self.negative = negative
        self.vector = vector
    }
}

/// Voiceprint embedding, active voiced duration, and active speech RMS loudness (dBFS) for one segment.
public struct SegmentVoiceprintMeta: Equatable, Sendable {
    public var vector: [Float]
    public var speechMS: Int64
    public var rmsDB: Float?

    public init(vector: [Float], speechMS: Int64, rmsDB: Float? = nil) {
        self.vector = vector
        self.speechMS = speechMS
        self.rmsDB = rmsDB
    }
}

extension Store {
    // MARK: - Voiceprints

    public func saveVoiceprint(
        segmentID: Int64,
        vector: [Float],
        speechMS: Int64,
        model: String,
        rmsDB: Float? = nil
    ) throws {
        try db.execute(
            "INSERT OR REPLACE INTO segment_voiceprints (segmentID, vector, speechMS, model, rmsDB) VALUES (?, ?, ?, ?, ?)",
            [
                .integer(segmentID),
                .blob(Voiceprint.encode(vector)),
                .integer(speechMS),
                .text(model),
                rmsDB.map { .real(Double($0)) } ?? .null,
            ]
        )
    }

    /// Marks a sentence as having too little speech for a voiceprint, so it is not tried again.
    public func markNoVoiceprint(segmentID: Int64, speechMS: Int64, model: String, rmsDB: Float? = nil) throws {
        try db.execute(
            "INSERT OR REPLACE INTO segment_voiceprints (segmentID, vector, speechMS, model, rmsDB) VALUES (?, ?, ?, ?, ?)",
            [
                .integer(segmentID),
                .blob(Data()),
                .integer(speechMS),
                .text(model),
                rmsDB.map { .real(Double($0)) } ?? .null,
            ]
        )
    }

    public func voiceprint(segmentID: Int64) throws -> [Float]? {
        try db.query("SELECT vector FROM segment_voiceprints WHERE segmentID = ?", [.integer(segmentID)]) {
            Voiceprint.decode($0.blob(0))
        }.first.flatMap { $0 }
    }

    /// Voiceprints of every sentence of a day that has one.
    public func voiceprints(onDay day: String) throws -> [Int64: [Float]] {
        try voiceprintMap(
            "SELECT v.segmentID, v.vector FROM segment_voiceprints v JOIN segments s ON s.id = v.segmentID WHERE s.day = ?",
            [.text(day)]
        )
    }

    /// Voiceprints together with voiced duration and RMS loudness for every sentence of `day`.
    public func voiceprintMetas(onDay day: String) throws -> [Int64: SegmentVoiceprintMeta] {
        let rows = try db.query(
            "SELECT v.segmentID, v.vector, v.speechMS, v.rmsDB FROM segment_voiceprints v JOIN segments s ON s.id = v.segmentID WHERE s.day = ?",
            [.text(day)]
        ) { stmt -> (Int64, [Float]?, Int64, Double?) in
            (stmt.integer(0), Voiceprint.decode(stmt.blob(1)), stmt.integer(2), stmt.isNull(3) ? nil : stmt.real(3))
        }
        var map: [Int64: SegmentVoiceprintMeta] = [:]
        for (id, vec, ms, rms) in rows {
            if let vec {
                map[id] = SegmentVoiceprintMeta(vector: vec, speechMS: ms, rmsDB: rms.map(Float.init))
            }
        }
        return map
    }

    /// Voiceprints of every sentence that has one, whatever the day.
    public func allVoiceprints() throws -> [Int64: [Float]] {
        try voiceprintMap("SELECT segmentID, vector FROM segment_voiceprints", [])
    }

    private func voiceprintMap(_ sql: String, _ values: [SQLValue]) throws -> [Int64: [Float]] {
        var map: [Int64: [Float]] = [:]
        for (id, vector) in try db.query(sql, values, { ($0.integer(0), Voiceprint.decode($0.blob(1))) }) {
            if let vector { map[id] = vector }
        }
        return map
    }

    /// Sentences with audio on disk that have not been looked at by `model` yet, oldest first.
    public func segmentsAwaitingVoiceprint(model: String, limit: Int = 200) throws -> [SegmentRecord] {
        let columns = Self.segmentColumns.split(separator: ",").map { "s." + $0.trimmingCharacters(in: .whitespaces) }.joined(separator: ", ")
        return try db.query(
            """
            SELECT \(columns) FROM segments s
            JOIN chunks c ON c.id = s.chunkID AND c.audioState = 'kept'
            LEFT JOIN segment_voiceprints v ON v.segmentID = s.id AND v.model = ?
            WHERE v.segmentID IS NULL
            ORDER BY s.startMS
            LIMIT \(max(0, limit))
            """,
            [.text(model)],
            Self.readSegment
        )
    }

    /// Drops voiceprints made by other models, so they are made again by the current one.
    public func removeVoiceprints(notMadeBy model: String) throws {
        try db.execute("DELETE FROM segment_voiceprints WHERE model <> ?", [.text(model)])
    }

    // MARK: - Speaker samples

    public func addSpeakerSample(speakerID: String, segmentID: Int64, negative: Bool) throws {
        try db.execute(
            "INSERT OR REPLACE INTO speaker_samples (speakerID, segmentID, negative) VALUES (?, ?, ?)",
            [.text(speakerID), .integer(segmentID), .integer(negative ? 1 : 0)]
        )
    }

    /// Forgets what the user said about a sentence's speaker, before it is said again.
    public func removePositiveSamples(segmentID: Int64) throws {
        try db.execute("DELETE FROM speaker_samples WHERE segmentID = ? AND negative = 0", [.integer(segmentID)])
    }

    public func removeSpeakerSample(speakerID: String, segmentID: Int64) throws {
        try db.execute("DELETE FROM speaker_samples WHERE speakerID = ? AND segmentID = ?", [.text(speakerID), .integer(segmentID)])
    }

    // MARK: - Direct voiceprint enrollments

    /// Saves a directly recorded voiceprint sample for `speakerID` (e.g. 8-second enrollment).
    public func addSpeakerEnrollment(
        speakerID: String,
        vector: [Float],
        speechMS: Int64,
        model: String,
        createdMS: Int64 = DayTime.nowMS()
    ) throws {
        try db.execute(
            "INSERT INTO speaker_enrollments (speakerID, vector, speechMS, model, createdMS) VALUES (?, ?, ?, ?, ?)",
            [.text(speakerID), .blob(Voiceprint.encode(vector)), .integer(speechMS), .text(model), .integer(createdMS)]
        )
    }

    public func deleteSpeakerEnrollments(speakerID: String) throws {
        try db.execute("DELETE FROM speaker_enrollments WHERE speakerID = ?", [.text(speakerID)])
    }

    /// Counts how many enrolled and transcript-labelled positive voiceprint samples each speaker has.
    public func speakerSampleCounts(model: String? = nil) throws -> [String: (enrolled: Int, labelled: Int)] {
        var counts: [String: (enrolled: Int, labelled: Int)] = [:]
        let enrolledRows: [(String, Int)]
        if let model {
            enrolledRows = try db.query(
                "SELECT speakerID, COUNT(*) FROM speaker_enrollments WHERE model = ? GROUP BY speakerID",
                [.text(model)]
            ) { ($0.text(0), Int($0.integer(1))) }
        } else {
            enrolledRows = try db.query(
                "SELECT speakerID, COUNT(*) FROM speaker_enrollments GROUP BY speakerID",
                []
            ) { ($0.text(0), Int($0.integer(1))) }
        }
        for (id, count) in enrolledRows {
            var entry = counts[id] ?? (0, 0)
            entry.enrolled = count
            counts[id] = entry
        }
        let labelledRows = try db.query(
            """
            SELECT p.speakerID, COUNT(*) FROM speaker_samples p
            JOIN segment_voiceprints v ON v.segmentID = p.segmentID AND length(v.vector) > 0
            WHERE p.negative = 0
            GROUP BY p.speakerID
            """,
            []
        ) { ($0.text(0), Int($0.integer(1))) }
        for (id, count) in labelledRows {
            var entry = counts[id] ?? (0, 0)
            entry.labelled = count
            counts[id] = entry
        }
        return counts
    }

    /// Every sample that has a voiceprint: both manual segment labels and direct voice enrollments.
    public func speakerSamples() throws -> [SpeakerSample] {
        let fromSegments = try db.query(
            """
            SELECT p.speakerID, p.segmentID, p.negative, v.vector FROM speaker_samples p
            JOIN segment_voiceprints v ON v.segmentID = p.segmentID
            """,
            []
        ) { s -> SpeakerSample? in
            guard let vector = Voiceprint.decode(s.blob(3)) else { return nil }
            return SpeakerSample(speakerID: s.text(0), segmentID: s.integer(1), negative: s.integer(2) != 0, vector: vector)
        }.compactMap { $0 }

        // Direct enrollments use negative synthetic segment IDs so they never collide with real segments.
        let fromEnrollments = try db.query(
            "SELECT speakerID, id, vector FROM speaker_enrollments ORDER BY id",
            []
        ) { s -> SpeakerSample? in
            guard let vector = Voiceprint.decode(s.blob(2)) else { return nil }
            return SpeakerSample(speakerID: s.text(0), segmentID: -s.integer(1), negative: false, vector: vector)
        }.compactMap { $0 }

        return fromSegments + fromEnrollments
    }

    /// Sentences labelled by hand that are not samples yet (labels made before voiceprints).
    public func manualLabelsWithoutSample() throws -> [SegmentRecord] {
        let columns = Self.segmentColumns.split(separator: ",").map { "s." + $0.trimmingCharacters(in: .whitespaces) }.joined(separator: ", ")
        return try db.query(
            """
            SELECT \(columns) FROM segments s
            JOIN segment_voiceprints v ON v.segmentID = s.id AND length(v.vector) > 0
            LEFT JOIN speaker_samples p ON p.segmentID = s.id AND p.negative = 0
            WHERE s.speakerID IS NOT NULL AND (s.speakerSource IS NULL OR s.speakerSource = 'manual') AND p.segmentID IS NULL
            """,
            [],
            Self.readSegment
        )
    }

    /// Days that have sentences, newest first.
    public func segmentDays() throws -> [String] {
        try db.query("SELECT DISTINCT day FROM segments ORDER BY day DESC", []) { $0.text(0) }
    }
}
