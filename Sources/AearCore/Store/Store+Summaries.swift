import Foundation

/// A single AI-extracted action item anchored to the conversation's wall-clock audio.
public struct ActionItem: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String
    public var owner: String
    public var task: String
    public var timeMS: Int64?
    public var segmentID: Int64?
    public var isDone: Bool

    public init(
        id: String = UUID().uuidString,
        owner: String,
        task: String,
        timeMS: Int64? = nil,
        segmentID: Int64? = nil,
        isDone: Bool = false
    ) {
        self.id = id
        self.owner = owner
        self.task = task
        self.timeMS = timeMS
        self.segmentID = segmentID
        self.isDone = isDone
    }

    private enum CodingKeys: String, CodingKey {
        case id, owner, task, timeMS, segmentID, isDone
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        owner = (try? c.decode(String.self, forKey: .owner)) ?? "待定"
        task = try c.decode(String.self, forKey: .task)
        timeMS = try? c.decodeIfPresent(Int64.self, forKey: .timeMS)
        segmentID = try? c.decodeIfPresent(Int64.self, forKey: .segmentID)
        isDone = (try? c.decode(Bool.self, forKey: .isDone)) ?? false
    }
}

/// A user-created manual todo item persisted locally alongside AI-extracted action items.
public struct ManualTodoRecord: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String
    public var task: String
    public var owner: String
    public var day: String
    public var createdMS: Int64
    public var isDone: Bool

    public init(
        id: String = UUID().uuidString,
        task: String,
        owner: String = "我",
        day: String = DayTime.dayKey(for: Date()),
        createdMS: Int64 = DayTime.nowMS(),
        isDone: Bool = false
    ) {
        self.id = id
        self.task = task
        self.owner = owner
        self.day = day
        self.createdMS = createdMS
        self.isDone = isDone
    }
}

/// Cached AI summary, key points, and action items for one `Conversation` on a given day.
public struct ConversationSummaryRecord: Codable, Equatable, Sendable, Identifiable {
    public var day: String
    public var conversationStartMS: Int64
    public var conversationEndMS: Int64
    public var title: String
    public var summary: String
    public var keyPoints: [String]
    public var actionItems: [ActionItem]
    public var model: String
    public var updatedMS: Int64

    public var id: Int64 { conversationStartMS }

    public init(
        day: String,
        conversationStartMS: Int64,
        conversationEndMS: Int64,
        title: String,
        summary: String,
        keyPoints: [String],
        actionItems: [ActionItem],
        model: String,
        updatedMS: Int64 = DayTime.nowMS()
    ) {
        self.day = day
        self.conversationStartMS = conversationStartMS
        self.conversationEndMS = conversationEndMS
        self.title = title
        self.summary = summary
        self.keyPoints = keyPoints
        self.actionItems = actionItems
        self.model = model
        self.updatedMS = updatedMS
    }
}

public extension Store {
    func upsertConversationSummary(_ record: ConversationSummaryRecord) throws {
        let encoder = JSONEncoder()
        let keyPointsJSON = String(decoding: try encoder.encode(record.keyPoints), as: UTF8.self)
        let actionItemsJSON = String(decoding: try encoder.encode(record.actionItems), as: UTF8.self)

        try db.execute(
            """
            INSERT INTO conversation_summaries (
                day, conversationStartMS, conversationEndMS, title, summary,
                keyPointsJSON, actionItemsJSON, model, updatedMS
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(day, conversationStartMS) DO UPDATE SET
                conversationEndMS = excluded.conversationEndMS,
                title = excluded.title,
                summary = excluded.summary,
                keyPointsJSON = excluded.keyPointsJSON,
                actionItemsJSON = excluded.actionItemsJSON,
                model = excluded.model,
                updatedMS = excluded.updatedMS
            """,
            [
                .text(record.day),
                .integer(record.conversationStartMS),
                .integer(record.conversationEndMS),
                .text(record.title),
                .text(record.summary),
                .text(keyPointsJSON),
                .text(actionItemsJSON),
                .text(record.model),
                .integer(record.updatedMS),
            ]
        )
    }

    func conversationSummaries(onDay day: String) throws -> [ConversationSummaryRecord] {
        let decoder = JSONDecoder()
        return try db.query(
            """
            SELECT day, conversationStartMS, conversationEndMS, title, summary,
                   keyPointsJSON, actionItemsJSON, model, updatedMS
            FROM conversation_summaries
            WHERE day = ?
            ORDER BY conversationStartMS
            """,
            [.text(day)]
        ) { s in
            let keyPoints = (try? decoder.decode([String].self, from: Data(s.text(5).utf8))) ?? []
            let actionItems = (try? decoder.decode([ActionItem].self, from: Data(s.text(6).utf8))) ?? []
            return ConversationSummaryRecord(
                day: s.text(0),
                conversationStartMS: s.integer(1),
                conversationEndMS: s.integer(2),
                title: s.text(3),
                summary: s.text(4),
                keyPoints: keyPoints,
                actionItems: actionItems,
                model: s.text(7),
                updatedMS: s.integer(8)
            )
        }
    }

    func deleteConversationSummary(day: String, conversationStartMS: Int64) throws {
        try db.execute(
            "DELETE FROM conversation_summaries WHERE day = ? AND conversationStartMS = ?",
            [.text(day), .integer(conversationStartMS)]
        )
    }

    func recentConversationSummaries(limitDays: Int = 14) throws -> [ConversationSummaryRecord] {
        let decoder = JSONDecoder()
        let cutoffDay: String? = limitDays > 0
            ? DayTime.dayKey(for: Date().addingTimeInterval(TimeInterval(-limitDays * 86_400)))
            : nil
        let decode: (SQLiteStatement) -> ConversationSummaryRecord = { s in
            let keyPoints = (try? decoder.decode([String].self, from: Data(s.text(5).utf8))) ?? []
            let actionItems = (try? decoder.decode([ActionItem].self, from: Data(s.text(6).utf8))) ?? []
            return ConversationSummaryRecord(
                day: s.text(0),
                conversationStartMS: s.integer(1),
                conversationEndMS: s.integer(2),
                title: s.text(3),
                summary: s.text(4),
                keyPoints: keyPoints,
                actionItems: actionItems,
                model: s.text(7),
                updatedMS: s.integer(8)
            )
        }
        if let cutoffDay {
            return try db.query(
                """
                SELECT day, conversationStartMS, conversationEndMS, title, summary,
                       keyPointsJSON, actionItemsJSON, model, updatedMS
                FROM conversation_summaries
                WHERE day >= ?
                ORDER BY conversationStartMS DESC
                """,
                [.text(cutoffDay)]
            ) { decode($0) }
        } else {
            return try db.query(
                """
                SELECT day, conversationStartMS, conversationEndMS, title, summary,
                       keyPointsJSON, actionItemsJSON, model, updatedMS
                FROM conversation_summaries
                ORDER BY conversationStartMS DESC
                """,
                []
            ) { decode($0) }
        }
    }

    @discardableResult
    func setActionItemDone(day: String, conversationStartMS: Int64, actionItemID: String, isDone: Bool) throws -> Bool {
        let summaries = try conversationSummaries(onDay: day)
        guard var target = summaries.first(where: { $0.conversationStartMS == conversationStartMS }),
              let idx = target.actionItems.firstIndex(where: { $0.id == actionItemID }) else {
            return false
        }
        target.actionItems[idx].isDone = isDone
        target.updatedMS = DayTime.nowMS()
        try upsertConversationSummary(target)
        return true
    }

    @discardableResult
    func deleteActionItem(day: String, conversationStartMS: Int64, actionItemID: String) throws -> Bool {
        let summaries = try conversationSummaries(onDay: day)
        guard var target = summaries.first(where: { $0.conversationStartMS == conversationStartMS }),
              let idx = target.actionItems.firstIndex(where: { $0.id == actionItemID }) else {
            return false
        }
        target.actionItems.remove(at: idx)
        target.updatedMS = DayTime.nowMS()
        try upsertConversationSummary(target)
        return true
    }

    func manualTodos() throws -> [ManualTodoRecord] {
        let rows: [String] = try db.query("SELECT value FROM meta WHERE key = 'manual_todos'", []) { $0.text(0) }
        guard let raw = rows.first, let data = raw.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([ManualTodoRecord].self, from: data)) ?? []
    }

    func saveManualTodos(_ items: [ManualTodoRecord]) throws {
        let data = try JSONEncoder().encode(items)
        let json = String(decoding: data, as: UTF8.self)
        try db.execute(
            "INSERT OR REPLACE INTO meta(key, value) VALUES('manual_todos', ?)",
            [.text(json)]
        )
    }
}
