import CoreAudio
import Darwin
import Foundation

/// Known online meeting and voice/video call apps that A-ear can detect automatically via
/// CoreAudio process state.
public enum MeetingApp: String, Codable, Equatable, Sendable, CaseIterable {
    case tencentMeeting
    case feishu
    case weChat
    case weCom
    case faceTime
    case zoom
    case teams
    case dingTalk
    case qq
    case slack
    case discord
    /// Generic fallback for any other app (e.g. browser Google Meet / Telegram / WhatsApp)
    /// that is simultaneously capturing mic input and playing audio output.
    case otherCall

    public var displayName: String {
        switch self {
        case .tencentMeeting: return "腾讯会议"
        case .feishu: return "飞书会议"
        case .weChat: return "微信通话"
        case .weCom: return "企业微信"
        case .faceTime: return "FaceTime / 电话"
        case .zoom: return "Zoom"
        case .teams: return "Teams"
        case .dingTalk: return "钉钉"
        case .qq: return "QQ 通话"
        case .slack: return "Slack"
        case .discord: return "Discord"
        case .otherCall: return "通话/会议"
        }
    }

    public static func match(bundleID: String, executablePath: String) -> MeetingApp? {
        let bid = bundleID.lowercased()
        let path = executablePath.lowercased()
        if bid.hasPrefix("com.tencent.meeting") || bid.hasPrefix("com.tencent.wemeet")
            || path.contains("/tencentmeeting.app/") || path.contains("wemeet") {
            return .tencentMeeting
        }
        if bid.hasPrefix("com.bytedance.macos.feishu") || bid.hasPrefix("com.bytedance.feishu")
            || bid.hasPrefix("com.electron.lark")
            || path.contains("/lark.app/") || path.contains("/feishu.app/") {
            return .feishu
        }
        if bid.hasPrefix("com.tencent.xinwechat") || bid.contains("wechat") || path.contains("/wechat.app/") {
            return .weChat
        }
        if bid.hasPrefix("com.tencent.weworkmac") || path.contains("/wework.app/") || path.contains("企业微信.app/") {
            return .weCom
        }
        if bid.hasPrefix("com.apple.facetime") || bid.hasPrefix("com.apple.avconferenced")
            || bid.hasPrefix("com.apple.callservicesd") || path.hasSuffix("/avconferenced")
            || path.contains("/facetime.app/") {
            return .faceTime
        }
        if bid.hasPrefix("us.zoom.xos") || path.contains("/zoom.us.app/") {
            return .zoom
        }
        if bid.hasPrefix("com.microsoft.teams") || path.contains("teams.app/") {
            return .teams
        }
        if bid.hasPrefix("com.alibaba.dingtalkmac") || path.contains("/dingtalk.app/") {
            return .dingTalk
        }
        if (!bid.hasPrefix("com.tencent.qqmusic") && (bid == "com.tencent.qq" || bid.hasPrefix("com.tencent.qq.")))
            || path.contains("/qq.app/") {
            return .qq
        }
        if bid.hasPrefix("com.tinyspeck.slackmacgap") || path.contains("/slack.app/") {
            return .slack
        }
        if bid.hasPrefix("com.hnc.discord") || path.contains("/discord.app/") {
            return .discord
        }
        return nil
    }
}

/// Snapshot of an active meeting detected via CoreAudio process input activity.
public struct ActiveMeeting: Equatable, Sendable {
    public var app: MeetingApp
    /// CoreAudio process object IDs belonging to this meeting app (used for targeted audio tapping).
    public var processObjectIDs: [AudioObjectID]

    public init(app: MeetingApp, processObjectIDs: [AudioObjectID]) {
        self.app = app
        self.processObjectIDs = processObjectIDs
    }
}

/// Watches CoreAudio's process list to detect whether the user is currently in a Tencent Meeting,
/// Feishu/Lark meeting, Zoom, Teams, or DingTalk call.
///
/// Checking `kAudioProcessPropertyIsRunningInput` avoids false positives when Feishu or Tencent
/// Meeting is merely open in the background for chat.
public final class MeetingDetector: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.four.aear.meeting-detector", qos: .utility)
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var onChange: (@Sendable (ActiveMeeting?) -> Void)?
    private var current: ActiveMeeting?
    private var missingSince: Date?
    private var consecutiveFallbackPolls = 0

    /// Brief mute or reconnect should not immediately tear down the system audio tap.
    private let endGraceSeconds: TimeInterval = 6

    public init() {}

    public func start(onChange: @escaping @Sendable (ActiveMeeting?) -> Void) {
        stop()
        lock.lock()
        self.onChange = onChange
        lock.unlock()

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .seconds(2))
        timer.setEventHandler { [weak self] in
            self?.poll()
        }
        lock.lock()
        self.timer = timer
        lock.unlock()
        timer.resume()
    }

    public func stop() {
        lock.lock()
        let activeTimer = timer
        timer = nil
        onChange = nil
        current = nil
        missingSince = nil
        consecutiveFallbackPolls = 0
        lock.unlock()
        activeTimer?.cancel()
    }

    private func poll() {
        let detected = Self.detectActiveMeeting()
        let now = Date()

        lock.lock()
        let previous = current
        var next = previous
        if let detected {
            missingSince = nil
            if detected.app == .otherCall && previous == nil {
                // Require 2 consecutive polls (~2–4s sustained mic + speaker IO) before starting a
                // global system audio tap for an unknown process, so brief mic probes never glitch music.
                consecutiveFallbackPolls += 1
                if consecutiveFallbackPolls >= 2 {
                    next = detected
                }
            } else {
                consecutiveFallbackPolls = 0
                next = detected
            }
        } else if previous != nil {
            consecutiveFallbackPolls = 0
            if let since = missingSince {
                if now.timeIntervalSince(since) >= endGraceSeconds {
                    next = nil
                    missingSince = nil
                }
            } else {
                missingSince = now
            }
        } else {
            consecutiveFallbackPolls = 0
        }
        let changed = next != previous
        current = next
        let handler = onChange
        lock.unlock()

        if changed {
            handler?(next)
        }
    }

    // MARK: - CoreAudio Process Inspection

    /// Returns the currently active meeting or voice/video call (if any).
    /// 1. Matches known call/meeting apps (Tencent Meeting, Feishu, WeChat, FaceTime, Zoom, etc.)
    ///    whenever their CoreAudio process has active microphone input (`IsRunningInput`).
    /// 2. Falls back to detecting any other non-A-ear process that is simultaneously running both
    ///    microphone input AND audio output (e.g. browser WebRTC calls like Google Meet / Telegram).
    public static func detectActiveMeeting() -> ActiveMeeting? {
        let objects = allAudioProcessObjects()
        guard !objects.isEmpty else { return nil }
        let myPID = getpid()

        var processesByApp: [MeetingApp: [AudioObjectID]] = [:]
        var activeApp: MeetingApp?
        var fallbackCallObjects: [AudioObjectID] = []

        for obj in objects {
            // Check microphone activity FIRST before touching bundle IDs, proc_pidpath, or string matching.
            // When idle (>95% of polls), this skips ~95% of syscalls and allocations.
            guard isProcessRunningInput(obj) else { continue }
            let pid = processPID(obj)
            if pid == myPID { continue }
            let bundleID = processBundleID(obj)
            let path = pid > 0 ? executablePath(for: pid) : ""

            if let app = MeetingApp.match(bundleID: bundleID, executablePath: path) {
                processesByApp[app, default: []].append(obj)
                if activeApp == nil {
                    activeApp = app
                }
            } else if !Self.isIgnoredSystemProcess(bundleID: bundleID, executablePath: path),
                      isProcessRunningOutput(obj) {
                fallbackCallObjects.append(obj)
            }
        }

        if let app = activeApp {
            return ActiveMeeting(app: app, processObjectIDs: processesByApp[app] ?? [])
        }
        if !fallbackCallObjects.isEmpty {
            return ActiveMeeting(app: .otherCall, processObjectIDs: fallbackCallObjects)
        }
        return nil
    }

    /// CoreAudio process object ID for A-ear itself, so global system taps can exclude A-ear's
    /// own playback audio.
    public static func currentProcessObjectID() -> AudioObjectID? {
        let myPID = getpid()
        return allAudioProcessObjects().first { processPID($0) == myPID }
    }

    /// Returns sorted CoreAudio process object IDs to exclude from system playback taps:
    /// A-ear itself, music/video/podcast players, system/stock alert apps, and optionally
    /// web browser processes when no browser is actively capturing microphone input.
    public static func excludedSystemAudioProcessObjectIDs(excludeIdleBrowsers: Bool) -> [AudioObjectID] {
        let objects = allAudioProcessObjects()
        guard !objects.isEmpty else { return [] }
        let myPID = getpid()

        var excluded: Set<AudioObjectID> = []
        var browserObjects: [AudioObjectID] = []
        var anyBrowserRunningInput = false

        for obj in objects {
            let pid = processPID(obj)
            if pid == myPID {
                excluded.insert(obj)
                continue
            }
            let bundleID = processBundleID(obj)
            let path = pid > 0 ? executablePath(for: pid) : ""

            if isExcludedMediaOrAlertProcess(bundleID: bundleID, executablePath: path) {
                excluded.insert(obj)
                continue
            }
            if excludeIdleBrowsers && isWebBrowserProcess(bundleID: bundleID, executablePath: path) {
                browserObjects.append(obj)
                if isProcessRunningInput(obj) {
                    anyBrowserRunningInput = true
                }
            }
        }

        if excludeIdleBrowsers && !anyBrowserRunningInput {
            excluded.formUnion(browserObjects)
        }
        return excluded.sorted()
    }

    /// Music players, dedicated video players, and system/stock alert processes that should never
    /// bleed into the remote ("对方") track of a call or lecture recording.
    public static func isExcludedMediaOrAlertProcess(bundleID: String, executablePath: String) -> Bool {
        if MeetingApp.match(bundleID: bundleID, executablePath: executablePath) != nil {
            return false
        }
        let bid = bundleID.lowercased()
        let path = executablePath.lowercased()

        let excludedPrefixes = [
            // Music / podcast / radio apps
            "com.netease.163music",
            "com.tencent.qqmusic",
            "com.apple.music",
            "com.apple.podcasts",
            "com.spotify.client",
            "com.kugou.",
            "com.kuwo.",
            "com.roon.",
            "com.foobar2000.",
            "com.vox.",
            "com.douban.fm",
            "com.ximalaya.",
            // Dedicated video / streaming entertainment players
            "com.colliderli.iina",
            "org.videolan.vlc",
            "com.apple.tv",
            "com.apple.quicktimeplayerx",
            "tv.danmaku.bili",
            "com.bilibili.",
            "com.douyin.",
            "com.iqiyi.",
            "com.youku.",
            "com.tencent.qlive",
            "io.mpv",
            "com.movist.",
            "com.firecore.infuse",
            // System beeps & stock-ticker alert apps
            "systemsoundserverd",
            "cn.futu.niuniu",
            "com.tigerbrokers.",
            "com.eastmoney.",
            "com.ths.",
        ]
        if excludedPrefixes.contains(where: { bid == $0 || bid.hasPrefix($0) }) {
            return true
        }

        let excludedPaths = [
            "/neteasemusic.app/",
            "/qqmusic.app/",
            "/music.app/",
            "/podcasts.app/",
            "/spotify.app/",
            "/iina.app/",
            "/vlc.app/",
            "/bilibili.app/",
            "/quicktime player.app/",
        ]
        if excludedPaths.contains(where: { path.contains($0) }) {
            return true
        }
        return path.hasSuffix("/systemsoundserverd")
    }

    /// Web browsers and their WebKit audio/GPU helpers. Excluded during native app calls when
    /// no browser is actively capturing microphone input, so background videos do not bleed in.
    public static func isWebBrowserProcess(bundleID: String, executablePath: String) -> Bool {
        if MeetingApp.match(bundleID: bundleID, executablePath: executablePath) != nil {
            return false
        }
        let bid = bundleID.lowercased()
        let path = executablePath.lowercased()

        let browserPrefixes = [
            "com.google.chrome",
            "com.apple.safari",
            "com.apple.webkit.gpu",
            "com.apple.webkit.webcontent",
            "org.mozilla.firefox",
            "org.mozilla.plugincontainer",
            "com.microsoft.edgemac",
            "company.thebrowser.browser",
            "com.brave.browser",
            "com.vivaldi.",
            "com.operasoftware.",
            "com.work.pc.doubao",
        ]
        if browserPrefixes.contains(where: { bid == $0 || bid.hasPrefix($0) }) {
            return true
        }

        let browserPaths = [
            "/google chrome.app/",
            "/safari.app/",
            "/firefox.app/",
            "/microsoft edge.app/",
            "/arc.app/",
            "/brave browser.app/",
        ]
        return browserPaths.contains(where: { path.contains($0) })
    }

    static func allAudioProcessObjects() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var objects = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &objects) == noErr else {
            return []
        }
        return objects
    }

    private static func processPID(_ objectID: AudioObjectID) -> pid_t {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &pid) == noErr else { return 0 }
        return pid
    }

    private static func processBundleID(_ objectID: AudioObjectID) -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var raw: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &raw) == noErr,
              let cf = raw?.takeRetainedValue() else { return "" }
        return cf as String
    }

    private static func isProcessRunningInput(_ objectID: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningInput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &running) == noErr else { return false }
        return running != 0
    }

    private static func isProcessRunningOutput(_ objectID: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &running) == noErr else { return false }
        return running != 0
    }

    public static func isIgnoredSystemProcess(bundleID: String, executablePath: String) -> Bool {
        let bid = bundleID.lowercased()
        let path = executablePath.lowercased()
        let ignoredPrefixes = [
            "com.apple.corespeech",
            "com.apple.assistantd",
            "com.apple.sirincservice",
            "com.apple.controlcenter",
            "com.apple.audiomxd",
            "com.apple.mediaremoted",
            "com.apple.replayd",
            "com.apple.universalaccessd",
            "com.apple.cmio.",
            "systemsoundserverd",
        ]
        if ignoredPrefixes.contains(where: { bid == $0 || bid.hasPrefix($0) }) {
            return true
        }
        return path.hasSuffix("/systemsoundserverd")
            || path.hasSuffix("/corespeechd")
            || path.hasSuffix("/assistantd")
    }

    private static func executablePath(for pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return "" }
        return String(cString: buffer)
    }
}
