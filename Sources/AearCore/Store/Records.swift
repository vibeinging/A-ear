import Foundation

/// A recording file as the index knows it. The row outlives the audio: when the audio is deleted
/// by the retention policy or to free space, the row stays and only `audioState` changes.
public struct ChunkRecord: Codable, Equatable, Sendable, Identifiable {
    public var id: Int64
    /// Wall-clock instant of the first frame.
    public var startMS: Int64
    public var durationMS: Int64
    public var day: String
    /// Absolute path of the audio file, wherever it is now.
    public var filePath: String
    public var byteCount: Int64
    public var deviceName: String
    /// Audio the writer could not keep up with inside this chunk.
    public var droppedFrames: Int64
    public var audioState: AudioState
    public var origin: ChunkOrigin

    public init(
        id: Int64 = 0,
        startMS: Int64,
        durationMS: Int64,
        day: String,
        filePath: String,
        byteCount: Int64 = 0,
        deviceName: String = "",
        droppedFrames: Int64 = 0,
        audioState: AudioState = .kept,
        origin: ChunkOrigin = .recorded
    ) {
        self.id = id
        self.startMS = startMS
        self.durationMS = durationMS
        self.day = day
        self.filePath = filePath
        self.byteCount = byteCount
        self.deviceName = deviceName
        self.droppedFrames = droppedFrames
        self.audioState = audioState
        self.origin = origin
    }

    public var endMS: Int64 { startMS + durationMS }
    public var fileURL: URL { URL(fileURLWithPath: filePath) }

    /// Resolves the audio file URL even if the app sandbox container UUID changed across reinstalls.
    public func resolvedFileURL(
        recordingsRoot: URL = StorageLayout.defaultRecordingsDirectory,
        fileManager: FileManager = .default
    ) -> URL {
        if fileManager.fileExists(atPath: filePath) {
            return URL(fileURLWithPath: filePath)
        }
        let filename = URL(fileURLWithPath: filePath).lastPathComponent
        if !filename.isEmpty {
            let candidate = StorageLayout.dayDirectory(root: recordingsRoot, day: day).appendingPathComponent(filename)
            if fileManager.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return URL(fileURLWithPath: filePath)
    }
}

/// Whether the audio of a chunk is still on disk.
public enum AudioState: String, Codable, Sendable {
    /// The audio file exists.
    case kept
    /// Deleted on purpose (retention period, or to free space); text and timings are kept.
    case expired
    /// Gone for a reason A-ear did not cause, such as a file removed by hand.
    case missing
}

public enum ChunkOrigin: String, Codable, Sendable {
    case recorded
    /// Compressed after a crash or force quit, or found on disk without an index row.
    case recovered
    /// A file replayed as the input, for verification runs.
    case replay
}

/// Something that happened to the recorder or its storage. Messages never contain speech.
public enum EventKind: String, Codable, Sendable {
    case started
    case stopped
    case pausedByUser
    case resumed
    /// Recording stopped by A-ear because storage asked for it.
    case pausedByStorage
    case storageToStaging
    case storageRestored
    case stagedMoved
    case expired
    case purged
    case recovered
    case deviceChanged
    case sleep
    case wake
    case watchdogRestart
    case droppedAudio
    case error
    case settingsChanged
    case loginItem
    /// A chunk could not be transcribed. The message names the cause, never the speech.
    case transcriptionFailed
    /// The speech model was downloaded, or could not be.
    case languagePack

    public var label: String {
        switch self {
        case .started: return "开始录音"
        case .stopped: return "停止录音"
        case .pausedByUser: return "暂停录音"
        case .resumed: return "恢复录音"
        case .pausedByStorage: return "自动暂停"
        case .storageToStaging: return "转入暂存"
        case .storageRestored: return "存储恢复"
        case .stagedMoved: return "暂存搬回"
        case .expired: return "保留期清理"
        case .purged: return "空间清理"
        case .recovered: return "恢复"
        case .deviceChanged: return "输入设备"
        case .sleep: return "睡眠"
        case .wake: return "唤醒"
        case .watchdogRestart: return "自动重启"
        case .droppedAudio: return "丢帧"
        case .error: return "出错"
        case .settingsChanged: return "设置"
        case .loginItem: return "登录项"
        case .transcriptionFailed: return "转写失败"
        case .languagePack: return "语言包"
        }
    }
}

public struct EventRecord: Codable, Equatable, Sendable, Identifiable {
    public var id: Int64
    public var timeMS: Int64
    public var kind: EventKind
    public var message: String

    public init(id: Int64 = 0, timeMS: Int64, kind: EventKind, message: String = "") {
        self.id = id
        self.timeMS = timeMS
        self.kind = kind
        self.message = message
    }
}
