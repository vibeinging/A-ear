import Foundation

/// Modifier keys of a global shortcut, independent of the API that registers it.
public struct HotkeyModifiers: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let shift = HotkeyModifiers(rawValue: 1 << 0)
    public static let control = HotkeyModifiers(rawValue: 1 << 1)
    public static let option = HotkeyModifiers(rawValue: 1 << 2)
    public static let command = HotkeyModifiers(rawValue: 1 << 3)
}

/// A global shortcut: a virtual key code plus modifiers. nil disables the shortcut.
public struct HotkeyBinding: Equatable, Codable, Sendable {
    public var keyCode: UInt32
    public var modifiers: HotkeyModifiers

    public init(keyCode: UInt32, modifiers: HotkeyModifiers) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    public var symbol: String {
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        return text
    }
}

/// Whether A-ear records continuously all day or arms quietly and records only during calls/meetings.
public enum RecordingMode: String, Codable, Equatable, Sendable, CaseIterable {
    case continuous
    case meetingsOnly

    public var displayName: String {
        switch self {
        case .continuous: return "全天持续录音"
        case .meetingsOnly: return "仅通话 / 开会时自动录"
        }
    }

    public var shortName: String {
        switch self {
        case .continuous: return "全天录音"
        case .meetingsOnly: return "仅通话自动录"
        }
    }

    public var subtitle: String {
        switch self {
        case .continuous: return "全天后台收音，通话时自动切换双轨分声道"
        case .meetingsOnly: return "平时静默待命不录环境音；监测到微信/腾讯/飞书/浏览器通话自动双轨开录，挂断自动停止并总结"
        }
    }
}

/// Whether and when computer playback audio is mixed into recordings alongside the microphone.
public enum SystemAudioMode: String, Codable, Equatable, Sendable, CaseIterable {
    /// Record microphone only.
    case off
    /// Automatically mix meeting audio when Tencent Meeting, Feishu/Lark, etc. is in an active call.
    case autoInMeeting
    /// Always mix all system playback audio (excluding A-ear's own playback).
    case always

    public var displayName: String {
        switch self {
        case .off: return "关闭"
        case .autoInMeeting: return "通话/开会时自动开启"
        case .always: return "始终开启"
        }
    }
}

/// Optional daily/weekly schedule controlling when A-ear automatically starts and pauses recording.
public struct RecordingSchedule: Codable, Equatable, Sendable {
    /// When false, A-ear records continuously whenever the user leaves recording on.
    public var enabled: Bool
    /// `Calendar.component(.weekday)` values: 1 = Sunday, 2 = Monday ... 7 = Saturday.
    public var weekdays: Set<Int>
    /// Minutes since midnight (0...1439), e.g. 9 * 60 = 09:00.
    public var startMinutes: Int
    /// Minutes since midnight (0...1439), e.g. 20 * 60 = 20:00.
    public var endMinutes: Int

    public static let workdays: Set<Int> = [2, 3, 4, 5, 6]
    public static let everyDay: Set<Int> = [1, 2, 3, 4, 5, 6, 7]

    public init(
        enabled: Bool = false,
        weekdays: Set<Int> = RecordingSchedule.workdays,
        startMinutes: Int = 9 * 60,
        endMinutes: Int = 20 * 60
    ) {
        self.enabled = enabled
        self.weekdays = weekdays
        self.startMinutes = max(0, min(startMinutes, 1439))
        self.endMinutes = max(0, min(endMinutes, 1439))
    }

    /// Returns true when `date` falls inside an enabled scheduled recording window.
    public func isActive(at date: Date, calendar: Calendar = .current) -> Bool {
        guard enabled, !weekdays.isEmpty else { return false }
        let comps = calendar.dateComponents([.weekday, .hour, .minute], from: date)
        guard let weekday = comps.weekday, let hour = comps.hour, let minute = comps.minute else { return false }
        let mins = hour * 60 + minute

        if startMinutes == endMinutes {
            return weekdays.contains(weekday)
        }
        if startMinutes < endMinutes {
            return weekdays.contains(weekday) && mins >= startMinutes && mins < endMinutes
        }
        // Overnight window (e.g. 22:00 – 02:00): active after start on enabled day,
        // or before end on the day following an enabled day.
        if mins >= startMinutes {
            return weekdays.contains(weekday)
        }
        if mins < endMinutes {
            let prevWeekday = weekday == 1 ? 7 : (weekday - 1)
            return weekdays.contains(prevWeekday)
        }
        return false
    }

    public static func formatMinutes(_ total: Int) -> String {
        let clamped = max(0, min(total, 1439))
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }

    public var daysLabel: String {
        if weekdays == Self.everyDay { return "每天" }
        if weekdays == Self.workdays { return "工作日" }
        if weekdays == [1, 7] { return "周末" }
        let order: [(Int, String)] = [(2, "一"), (3, "二"), (4, "三"), (5, "四"), (6, "五"), (7, "六"), (1, "日")]
        let picked = order.filter { weekdays.contains($0.0) }.map(\.1)
        return picked.isEmpty ? "未选日期" : "周" + picked.joined(separator: "、")
    }

    public var summaryText: String {
        "\(daysLabel) \(Self.formatMinutes(startMinutes)) – \(Self.formatMinutes(endMinutes))"
    }
}

/// Everything the user can set. Stored in the index, so a verification run with its own data
/// folder never changes the real settings.
public struct AppSettings: Equatable, Sendable {
    public var startRecordingAtLaunch = true
    /// nil keeps recordings in the app's default folder.
    public var storageLocation: StorageLocation?
    public var retention = RetentionPolicy(days: 30)
    public var stagingLimitBytes = Int64.gibibyte
    public var diskGuard = DiskGuard()
    public var chunkSeconds = 300
    public var startAtLogin = false
    public var hotkey: HotkeyBinding?

    /// Delete the audio of chunks whose transcription found no speech. On by default so empty
    /// nights and weekends do not fill the disk.
    public var deleteSilentAudio = true
    /// Optional scheduled recording window (e.g. weekdays 09:00–20:00).
    public var recordingSchedule = RecordingSchedule()
    /// When enabled in continuous mode, pauses recording after the screen is locked and quiet for 2 minutes.
    public var pauseOnScreenLock = false
    /// CoreAudio UID of a specific microphone chosen by the user; nil follows the system default.
    public var inputDeviceUID: String?
    /// Last known display name of the chosen input device, shown if it is temporarily disconnected.
    public var inputDeviceName: String?
    /// Optional user-edited SKILL.md body; nil uses the built-in default template.
    public var customSkillMarkdown: String?
    /// Speaker diarization & voiceprint recognition configuration.
    public var diarization = DiarizationSettings()
    /// Whether to record continuously all day or only when an online call/meeting is active.
    public var recordingMode: RecordingMode = .continuous
    /// Whether to also capture computer system audio (defaults to auto-enabled during calls/meetings).
    public var systemAudioMode: SystemAudioMode = .autoInMeeting
    /// Whether this Mac listens on the local network (TLS-PSK encrypted) for paired iPhone/Watch audio chunks.
    public var lanSyncEnabled = false
    /// Whether this Mac also drains the ephemeral iCloud Drive Inbox (consume-and-delete) for cross-network sync.
    public var iCloudInboxEnabled = false
    /// True once the user has completed or dismissed the first-launch onboarding wizard.
    public var hasCompletedOnboarding = false
    /// Optional built-in OpenAI-compatible LLM for overlap fusion, ASR polishing, and summaries.
    public var llm = LLMSettings()

    public init() {}

    public var primaryLocation: StorageLocation { storageLocation ?? .defaultFolder }
}

extension AppSettings: Codable {
    private enum CodingKeys: String, CodingKey {
        case startRecordingAtLaunch, storageLocation, retention, stagingLimitBytes, diskGuard, chunkSeconds
        case startAtLogin, hotkey, deleteSilentAudio, recordingSchedule, pauseOnScreenLock, inputDeviceUID, inputDeviceName, customSkillMarkdown, diarization, recordingMode, systemAudioMode, lanSyncEnabled, iCloudInboxEnabled, hasCompletedOnboarding, llm
    }

    /// Every key may be missing or unreadable: settings written by an earlier build stay
    /// valid, and one bad value does not take the rest down with it.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func read<Value: Decodable>(_ key: CodingKeys, _ fallback: Value) -> Value {
            (try? values.decode(Value.self, forKey: key)) ?? fallback
        }
        startRecordingAtLaunch = read(.startRecordingAtLaunch, true)
        storageLocation = try? values.decode(StorageLocation.self, forKey: .storageLocation)
        retention = read(.retention, RetentionPolicy(days: 30))
        stagingLimitBytes = read(.stagingLimitBytes, Int64.gibibyte)
        diskGuard = read(.diskGuard, DiskGuard())
        chunkSeconds = read(.chunkSeconds, 300)
        startAtLogin = read(.startAtLogin, false)
        hotkey = try? values.decode(HotkeyBinding.self, forKey: .hotkey)
        deleteSilentAudio = read(.deleteSilentAudio, true)
        recordingSchedule = read(.recordingSchedule, RecordingSchedule())
        pauseOnScreenLock = read(.pauseOnScreenLock, false)
        inputDeviceUID = try? values.decode(String.self, forKey: .inputDeviceUID)
        inputDeviceName = try? values.decode(String.self, forKey: .inputDeviceName)
        customSkillMarkdown = try? values.decode(String.self, forKey: .customSkillMarkdown)
        diarization = read(.diarization, DiarizationSettings())
        recordingMode = read(.recordingMode, .continuous)
        systemAudioMode = read(.systemAudioMode, .autoInMeeting)
        lanSyncEnabled = read(.lanSyncEnabled, false)
        iCloudInboxEnabled = read(.iCloudInboxEnabled, false)
        hasCompletedOnboarding = read(.hasCompletedOnboarding, false)
        llm = read(.llm, LLMSettings())
    }
}

public final class SettingsStore: @unchecked Sendable {
    private static let key = "settings"
    private let store: Store

    public init(store: Store) {
        self.store = store
    }

    /// The stored settings, or the defaults when there are none or they cannot be read.
    public func load() -> AppSettings {
        store.value(Self.key) ?? AppSettings()
    }

    public func save(_ settings: AppSettings) throws {
        try store.setValue(Self.key, settings)
    }
}
