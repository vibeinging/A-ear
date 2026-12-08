import Foundation

/// A user-authored quick note or meeting annotation anchored to a wall-clock timestamp.
/// Stored alongside voice transcripts in SQLite and exposed to Agent Skills.
public struct NoteRecord: Equatable, Hashable, Codable, Sendable, Identifiable {
    public var id: Int64
    public var createdMS: Int64
    public var day: String
    public var text: String
    /// Optional `Conversation.startMS` when attached directly to a conversation card.
    public var conversationStartMS: Int64?

    public init(
        id: Int64 = 0,
        createdMS: Int64 = DayTime.nowMS(),
        day: String? = nil,
        text: String,
        conversationStartMS: Int64? = nil
    ) {
        self.id = id
        self.createdMS = createdMS
        self.day = day ?? DayTime.dayKey(forMS: createdMS)
        self.text = text
        self.conversationStartMS = conversationStartMS
    }
}

public extension Store {
    func insertNote(_ note: inout NoteRecord) throws {
        let trimmed = note.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        note.text = trimmed
        let convVal: SQLValue = note.conversationStartMS.map { .integer($0) } ?? .null
        try db.execute(
            "INSERT INTO notes (createdMS, day, text, conversationStartMS) VALUES (?, ?, ?, ?)",
            [.integer(note.createdMS), .text(note.day), .text(note.text), convVal]
        )
        note.id = db.lastInsertRowID
    }

    func notes(onDay day: String) throws -> [NoteRecord] {
        try db.query(
            "SELECT id, createdMS, day, text, conversationStartMS FROM notes WHERE day = ? ORDER BY createdMS, id",
            [.text(day)]
        ) { Self.readNote($0) }
    }

    func searchNotes(matching query: String, limit: Int = 50) throws -> [NoteRecord] {
        let pattern = "%\(query.trimmingCharacters(in: .whitespacesAndNewlines))%"
        return try db.query(
            "SELECT id, createdMS, day, text, conversationStartMS FROM notes WHERE text LIKE ? ORDER BY createdMS DESC LIMIT ?",
            [.text(pattern), .integer(Int64(limit))]
        ) { Self.readNote($0) }
    }

    func deleteNote(id: Int64) throws {
        try db.execute("DELETE FROM notes WHERE id = ?", [.integer(id)])
    }

    private static func readNote(_ s: SQLiteStatement) -> NoteRecord {
        NoteRecord(
            id: s.integer(0),
            createdMS: s.integer(1),
            day: s.text(2),
            text: s.text(3),
            conversationStartMS: s.isNull(4) ? nil : s.integer(4)
        )
    }
}
