import Foundation

/// The transcript of one export in a form other code can read back: `transcript.json`.
public struct HandoffTranscript: Codable, Equatable, Sendable {
    public struct Sentence: Codable, Equatable, Sendable {
        public var startMS: Int64
        public var endMS: Int64
        public var text: String
        /// Optional speaker identifier (present when speaker diarization is enabled).
        public var speakerID: String?
        /// Optional speaker display name such as "我" or "说话人 1".
        public var speaker: String?
        /// Present when multiple recording sources (e.g. ["mac", "watch"]) were merged for this sentence.
        public var sources: [String]?

        public init(
            startMS: Int64,
            endMS: Int64,
            text: String,
            speakerID: String? = nil,
            speaker: String? = nil,
            sources: [String]? = nil
        ) {
            self.startMS = startMS
            self.endMS = endMS
            self.text = text
            self.speakerID = speakerID
            self.speaker = speaker
            self.sources = sources
        }
    }

    public struct Conversation: Codable, Equatable, Sendable {
        public var startMS: Int64
        public var endMS: Int64
        public var sentences: [Sentence]

        public init(startMS: Int64, endMS: Int64, sentences: [Sentence]) {
            self.startMS = startMS
            self.endMS = endMS
            self.sentences = sentences
        }
    }

    public var day: String
    public var scope: String
    /// When the files were written, in ISO 8601 with the offset from UTC.
    public var generatedAt: String
    public var conversations: [Conversation]

    public init(day: String, scope: String, generatedAt: String, conversations: [Conversation]) {
        self.day = day
        self.scope = scope
        self.generatedAt = generatedAt
        self.conversations = conversations
    }
}

/// What a handoff folder holds, for whoever picks it up: `manifest.json`.
public struct HandoffManifest: Codable, Equatable, Sendable {
    public var day: String
    public var scope: String
    public var generatedAt: String
    public var conversations: Int
    public var sentences: Int
    public var files: [String]
    /// Audio chunks of this day still waiting to be transcribed (nil for ad-hoc exports).
    public var pendingChunks: Int?
    /// Audio chunks of this day whose transcription failed (nil for ad-hoc exports).
    public var failedChunks: Int?
    /// Whether speaker diarization was active ("off" / "localModel" / "onlineAPI").
    public var speakerDiarization: String?

    public init(
        day: String,
        scope: String,
        generatedAt: String,
        conversations: Int,
        sentences: Int,
        files: [String],
        pendingChunks: Int? = nil,
        failedChunks: Int? = nil,
        speakerDiarization: String? = nil
    ) {
        self.day = day
        self.scope = scope
        self.generatedAt = generatedAt
        self.conversations = conversations
        self.sentences = sentences
        self.files = files
        self.pendingChunks = pendingChunks
        self.failedChunks = failedChunks
        self.speakerDiarization = speakerDiarization
    }
}

/// Snapshot of active A-ear paths written to `paths.json` inside the app data folder so
/// exported Skills and read scripts stay accurate even after the user changes storage location.
public struct RuntimePaths: Codable, Equatable, Sendable {
    public var dataDir: String
    public var transcriptsDir: String
    public var databasePath: String
    public var recordingsDir: String
    public var stagingDir: String
    public var updatedAt: String

    public init(
        dataDir: String,
        transcriptsDir: String,
        databasePath: String,
        recordingsDir: String,
        stagingDir: String,
        updatedAt: String
    ) {
        self.dataDir = dataDir
        self.transcriptsDir = transcriptsDir
        self.databasePath = databasePath
        self.recordingsDir = recordingsDir
        self.stagingDir = stagingDir
        self.updatedAt = updatedAt
    }

    public static func write(
        recordingsDirectory: URL?,
        to fileURL: URL = StorageLayout.pathsFileURL,
        nowMS: Int64 = DayTime.nowMS(),
        timeZone: TimeZone = .current
    ) throws {
        try StorageLayout.ensureDirectory(fileURL.deletingLastPathComponent())
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        let snapshot = RuntimePaths(
            dataDir: StorageLayout.applicationSupportDirectory.path,
            transcriptsDir: StorageLayout.transcriptsDirectory.path,
            databasePath: StorageLayout.databaseURL.path,
            recordingsDir: (recordingsDirectory ?? StorageLayout.defaultRecordingsDirectory).path,
            stagingDir: StorageLayout.stagingDirectory.path,
            updatedAt: formatter.string(from: DayTime.date(fromMS: nowMS))
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(snapshot)
        try data.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}

/// Writes a transcript into a folder of its own, in a form an agent can read without knowing
/// anything about A-ear's database.
public enum DayExporter {
    /// How much is handed over.
    public enum Scope: String, Sendable {
        /// One conversation.
        case conversation
        /// Everything of the day that has been transcribed so far.
        case day
    }

    public enum ExportError: LocalizedError {
        /// There are no sentences to hand over.
        case nothingToExport

        public var errorDescription: String? {
            switch self {
            case .nothingToExport: return "没有可导出的转写文字"
            }
        }
    }

    /// What was written, and where.
    public struct Output: Equatable, Sendable {
        /// The folder of this export. Every export gets a new one.
        public let directory: URL
        public let transcriptMarkdown: URL
        public let transcriptJSON: URL
        public let manifest: URL
        public let sentenceCount: Int
    }

    /// The transcript being handed over. Times are on the wall clock.
    public struct Request: Sendable {
        public var scope: Scope
        /// In time order. A conversation without sentences is left out.
        public var conversations: [Conversation]
        public var nowMS: Int64
        public var timeZone: TimeZone

        public init(scope: Scope, conversations: [Conversation], nowMS: Int64, timeZone: TimeZone = .current) {
            self.scope = scope
            self.conversations = conversations
            self.nowMS = nowMS
            self.timeZone = timeZone
        }
    }

    public static func export(_ request: Request, to root: URL) throws -> Output {
        let conversations = request.conversations.filter { !$0.segments.isEmpty }.sorted { $0.startMS < $1.startMS }
        guard let first = conversations.first, let day = first.segments.first?.day else {
            throw ExportError.nothingToExport
        }
        let stamp = DayTime.clockString(forMS: request.nowMS, timeZone: request.timeZone).replacingOccurrences(of: ":", with: "")
        let directory = freshDirectory(root.appendingPathComponent(day, isDirectory: true), named: "\(request.scope.rawValue)-\(stamp)")
        try StorageLayout.ensureDirectory(directory)

        let generatedAt = Self.instant(request.nowMS, in: request.timeZone)
        let transcript = transcriptFile(day: day, scope: request.scope, generatedAt: generatedAt, conversations: conversations)
        let sentenceCount = conversations.reduce(0) { $0 + $1.segments.count }
        let manifest = HandoffManifest(
            day: day, scope: request.scope.rawValue, generatedAt: generatedAt,
            conversations: conversations.count, sentences: sentenceCount,
            files: [Self.transcriptMarkdownName, Self.transcriptJSONName, Self.manifestName]
        )

        let output = Output(
            directory: directory,
            transcriptMarkdown: directory.appendingPathComponent(Self.transcriptMarkdownName),
            transcriptJSON: directory.appendingPathComponent(Self.transcriptJSONName),
            manifest: directory.appendingPathComponent(Self.manifestName),
            sentenceCount: sentenceCount
        )
        try write(markdown(day: day, scope: request.scope, conversations: conversations, timeZone: request.timeZone), to: output.transcriptMarkdown)
        try write(encode(transcript), to: output.transcriptJSON)
        try write(encode(manifest), to: output.manifest)
        return output
    }

    /// Writes or updates the canonical per-day transcript folder (`<root>/<YYYY-MM-DD>/`) so
    /// external agents always have one stable path to read the latest transcript for that day.
    /// Returns nil when the day has no transcribed sentences yet.
    @discardableResult
    public static func syncDay(
        _ day: String,
        from store: Store,
        to root: URL = StorageLayout.transcriptsDirectory,
        nowMS: Int64 = DayTime.nowMS(),
        timeZone: TimeZone = .current,
        speakerDiarization: SpeakerDiarizationProvider = .off
    ) throws -> Output? {
        let segments = try store.segments(onDay: day)
        let chunks = try store.chunks(onDay: day)
        let chunkOrigins = Dictionary(uniqueKeysWithValues: chunks.map { ($0.id, $0.origin) })
        let callEvents = (try? store.callDetectionTimestampsMS(onDay: day, chunks: chunks)) ?? []
        let callChunkIDs = ConversationGrouper.inferCallChunkIDs(
            segments: segments,
            chunks: chunks,
            callEventTimesMS: callEvents
        )
        let conversations = ConversationGrouper.group(segments, callChunkIDs: callChunkIDs, chunkOrigins: chunkOrigins)
        guard !conversations.isEmpty else { return nil }

        let states = try store.transcripts(chunkIDs: chunks.map(\.id))
        var pending = 0
        var failed = 0
        for chunk in chunks where chunk.audioState == .kept {
            switch states[chunk.id]?.state {
            case nil: pending += 1
            case .failed: failed += 1
            case .done, .empty: break
            }
        }

        let directory = StorageLayout.dayDirectory(root: root, day: day)
        try StorageLayout.ensureDirectory(directory)

        let generatedAt = Self.instant(nowMS, in: timeZone)
        let transcript = transcriptFile(day: day, scope: .day, generatedAt: generatedAt, conversations: conversations)
        let sentenceCount = conversations.reduce(0) { $0 + $1.segments.count }
        let manifest = HandoffManifest(
            day: day,
            scope: Scope.day.rawValue,
            generatedAt: generatedAt,
            conversations: conversations.count,
            sentences: sentenceCount,
            files: [Self.transcriptMarkdownName, Self.transcriptJSONName, Self.manifestName],
            pendingChunks: pending,
            failedChunks: failed,
            speakerDiarization: speakerDiarization.rawValue
        )

        let output = Output(
            directory: directory,
            transcriptMarkdown: directory.appendingPathComponent(Self.transcriptMarkdownName),
            transcriptJSON: directory.appendingPathComponent(Self.transcriptJSONName),
            manifest: directory.appendingPathComponent(Self.manifestName),
            sentenceCount: sentenceCount
        )
        try write(markdown(day: day, scope: .day, conversations: conversations, timeZone: timeZone), to: output.transcriptMarkdown)
        try write(encode(transcript), to: output.transcriptJSON)
        try write(encode(manifest), to: output.manifest)
        return output
    }

    /// Syncs canonical daily transcript folders for every day that has transcribed text.
    @discardableResult
    public static func syncAllDays(
        from store: Store,
        to root: URL = StorageLayout.transcriptsDirectory,
        nowMS: Int64 = DayTime.nowMS(),
        timeZone: TimeZone = .current,
        speakerDiarization: SpeakerDiarizationProvider = .off
    ) throws -> [Output] {
        var outputs: [Output] = []
        for day in try store.transcribedDays() {
            if let output = try syncDay(day, from: store, to: root, nowMS: nowMS, timeZone: timeZone, speakerDiarization: speakerDiarization) {
                outputs.append(output)
            }
        }
        return outputs
    }

    // MARK: - Files

    public static let transcriptMarkdownName = "transcript.md"
    public static let transcriptJSONName = "transcript.json"
    public static let manifestName = "manifest.json"

    private static func transcriptFile(day: String, scope: Scope, generatedAt: String, conversations: [Conversation]) -> HandoffTranscript {
        HandoffTranscript(
            day: day, scope: scope.rawValue, generatedAt: generatedAt,
            conversations: conversations.map { conversation in
                HandoffTranscript.Conversation(
                    startMS: conversation.startMS, endMS: conversation.endMS,
                    sentences: conversation.segments.map {
                        let tiers = $0.mergedSourceTiers
                        return HandoffTranscript.Sentence(
                            startMS: $0.startMS,
                            endMS: $0.endMS,
                            text: Self.oneLine($0.displayText),
                            speakerID: $0.speakerID,
                            speaker: $0.displaySpeaker,
                            sources: tiers.count >= 2 ? tiers.map(\.code) : nil
                        )
                    }
                )
            }
        )
    }

    /// One heading per conversation, then its sentences with the time each starts.
    private static func markdown(day: String, scope: Scope, conversations: [Conversation], timeZone: TimeZone) -> String {
        func clock(_ ms: Int64) -> String { DayTime.clockString(forMS: ms, timeZone: timeZone) }
        let sentenceCount = conversations.reduce(0) { $0 + $1.segments.count }
        var lines: [String] = []
        switch scope {
        case .day:
            lines.append("# \(day) 的转写")
        case .conversation:
            lines.append("# \(day) 的一场对话")
        }
        lines.append("")
        lines.append("共 \(conversations.count) 场对话，\(sentenceCount) 句。时间都是这一天的本地时间，精确到秒。")
        for conversation in conversations {
            lines.append("")
            lines.append("## \(clock(conversation.startMS)) – \(clock(conversation.endMS))")
            lines.append("")
            for segment in conversation.segments {
                if let speaker = segment.displaySpeaker {
                    lines.append("[\(clock(segment.startMS))] \(oneLine(speaker))：\(oneLine(segment.displayText))")
                } else {
                    lines.append("[\(clock(segment.startMS))] \(oneLine(segment.displayText))")
                }
            }
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    /// Spoken text stays on one line whatever it contains, so a sentence cannot forge a heading
    /// or a line of the transcript.
    private static func oneLine(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    private static func instant(_ ms: Int64, in timeZone: TimeZone) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        return formatter.string(from: DayTime.date(fromMS: ms))
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    /// Readable by the owner only, like everything else A-ear writes.
    private static func write(_ text: String, to url: URL) throws {
        try write(Data(text.utf8), to: url)
    }

    private static func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// `<root>/<day>/<name>`, or `<name>-2`, `-3`… when an export in the same second got there first.
    private static func freshDirectory(_ dayDirectory: URL, named name: String) -> URL {
        var candidate = dayDirectory.appendingPathComponent(name, isDirectory: true)
        var attempt = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = dayDirectory.appendingPathComponent("\(name)-\(attempt)", isDirectory: true)
            attempt += 1
        }
        return candidate
    }
}
