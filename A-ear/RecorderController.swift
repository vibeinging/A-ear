import AVFoundation
import AearAudio
import AearCore
import AppKit
import Combine
import Foundation

/// Serialises start and stop, so that a restart asked for from two sides cannot interleave.
private actor CaptureSession {
    private let recorder: AudioRecorder

    init(recorder: AudioRecorder) {
        self.recorder = recorder
    }

    func start(
        deviceUID: String?,
        replayFile: URL?,
        onConfigurationChange: @escaping @Sendable () -> Void
    ) throws -> String {
        let source: CaptureSource
        if let replayFile {
            source = try FileCaptureSource(fileURL: replayFile, speed: 1, repeatForever: true)
        } else {
            let engineSource = EngineCaptureSource(deviceUID: deviceUID)
            engineSource.onConfigurationChange = onConfigurationChange
            source = engineSource
        }
        try recorder.start(using: source)
        return source.deviceName
    }

    func stop(waitForCompression: Bool = false) {
        recorder.stop(waitForCompression: waitForCompression)
    }
}

/// Runs CoreAudio system tap setup and teardown off `@MainActor` so starting or stopping
/// dual-track capture never stalls UI interactions.
private actor SystemAudioController {
    private let tap: SystemAudioTap

    init(tap: SystemAudioTap) {
        self.tap = tap
    }

    var isRunning: Bool { tap.isRunning }

    func start(scope: SystemAudioTap.Scope) throws {
        try tap.start(scope: scope)
    }

    func stop() {
        tap.stop()
    }
}

/// Isolated diagnostic event list so writing log lines never triggers `RecorderController.objectWillChange`.
@MainActor
final class EventLogState: ObservableObject {
    @Published fileprivate(set) var events: [EventRecord] = []
}

/// High-frequency audio level state isolated from `RecorderController` so live meters
/// never invalidate main windows, timelines, or settings cards.
@MainActor
final class AudioMeterState: ObservableObject {
    static let defaultLevels: [Float] = Array(repeating: 0.08, count: 14)

    @Published private(set) var currentLevel: Float = 0
    @Published private(set) var levelHistory: [Float] = AudioMeterState.defaultLevels
    @Published private(set) var isAudioStalled = false
    @Published private(set) var systemLevel: Float = 0
    @Published private(set) var hasSystemAudioSignal = false

    private var visibleSubscribers = 0

    func beginObserving() {
        visibleSubscribers += 1
    }

    func endObserving() {
        visibleSubscribers = max(0, visibleSubscribers - 1)
    }

    func push(normalized: Float) {
        if isAudioStalled { isAudioStalled = false }
        guard visibleSubscribers > 0 else { return }
        currentLevel = normalized
        var next = levelHistory
        if next.count >= 14 { next.removeFirst() }
        next.append(normalized)
        levelHistory = next
    }

    func pushSystem(peak: Float, hasSignal: Bool) {
        if hasSignal && !hasSystemAudioSignal {
            hasSystemAudioSignal = true
        }
        guard visibleSubscribers > 0 else { return }
        let normalized: Float = peak > 1e-5
            ? min(max((20 * log10(peak) + 60) / 52, 0.05), 1.0)
            : 0
        if abs(systemLevel - normalized) > 0.015 || (normalized == 0 && systemLevel != 0) {
            systemLevel = normalized
        }
    }

    func clearSystem() {
        if systemLevel != 0 { systemLevel = 0 }
        if hasSystemAudioSignal { hasSystemAudioSignal = false }
    }

    func clear(stalled: Bool = false) {
        if currentLevel != 0 { currentLevel = 0 }
        if levelHistory != Self.defaultLevels { levelHistory = Self.defaultLevels }
        if isAudioStalled != stalled { isAudioStalled = stalled }
        clearSystem()
    }
}

/// Owns the recorder for the menu bar app. It keeps recording while the user wants it, keeps
/// the index and the event log up to date, and reacts to storage, devices, sleep and stalls.
@MainActor
final class RecorderController: ObservableObject {
    enum Status: Equatable {
        /// Stopped on purpose, or not started yet.
        case idle
        /// Armed in meetings-only mode: waiting silently for an online call or meeting to start.
        case standby
        case recording
        /// A-ear stopped because storage asked for it; recording resumes on its own.
        case paused(reason: String)
        /// Recording is wanted but cannot start.
        case failed(reason: String)
    }

    @Published private(set) var status: Status = .idle {
        didSet {
            lanRecordingState.set(status == .recording)
            updateFreshnessTimer()
        }
    }
    @Published private(set) var wantsRecording = false
    @Published private(set) var settings: AppSettings
    @Published private(set) var todaySeconds: Double = 0
    @Published private(set) var chunkCount = 0
    @Published private(set) var deviceName = ""
    @Published private(set) var storageStatus = StorageStatus.initial
    /// Isolated diagnostic event log observed only when the user expands Diagnostics in Settings.
    let eventLog = EventLogState()
    var events: [EventRecord] { eventLog.events }
    /// The latest thing that went wrong without stopping the show.
    @Published private(set) var problem: String?
    /// Feedback shown in Settings after exporting or installing the Agent Skill.
    @Published private(set) var skillStatusMessage: String?
    @Published private(set) var isMigrating = false
    @Published private(set) var migrationStatusMessage: String?
    /// All currently connected macOS input devices (physical mics first, virtual last).
    @Published private(set) var inputDevices: [InputDevice] = []
    /// Isolated live audio meter & stall state observed only by compact meter views.
    let meter = AudioMeterState()
    /// Active online meeting (Tencent Meeting / Feishu / Zoom / etc.) detected via CoreAudio.
    @Published private(set) var activeMeeting: ActiveMeeting?
    /// True while system playback audio is actively being tapped and mixed into recordings.
    @Published private(set) var isSystemAudioActive = false
    /// Non-nil when starting the system audio tap failed (usually permission needed).
    @Published private(set) var systemAudioError: String?
    @Published private(set) var isTestingSystemAudio = false
    @Published private(set) var systemAudioTestMessage: String?
    /// Persisted flag set once macOS System Audio Capture has successfully started or probed.
    @Published private(set) var hasVerifiedSystemAudio: Bool = UserDefaults.standard.bool(forKey: "aear.hasVerifiedSystemAudio")
    /// Pairing code stored in macOS Keychain for mutually authenticated TLS-PSK LAN sync.
    @Published private(set) var lanPairingCode: String = ""
    /// Feedback shown after cleaning historical silent audio chunks.
    @Published private(set) var silentCleanupMessage: String?
    private var lastScheduleActive: Bool?
    private var lastLevelAt: Date = .distantPast

    let store: Store
    private let settingsStore: SettingsStore
    private let verification: AppEnvironment.Overrides
    private let recorder: AudioRecorder
    private let session: CaptureSession
    private let storage: StorageCoordinator
    private let housekeeper: Housekeeper
    private let keepAwake = KeepAwake()
    /// Disk work that must not block the menu.
    private let maintenanceQueue = DispatchQueue(label: "com.four.aear.maintenance", qos: .utility)
    private let deviceObserver = InputDeviceObserver()
    private let meetingDetector = MeetingDetector()
    private let systemAudioTap: SystemAudioTap
    private let systemAudio: SystemAudioController
    private var systemAudioGeneration: UInt64 = 0
    private var lanSyncServer: LanSyncServer?
    private let lanRecordingState = AtomicFlagBox()
    private let callActiveState = AtomicFlagBox()
    private var manualOverrideRecording = false
    /// Published mirror of `manualOverrideRecording` so UI distinguishes ad-hoc recording from call recording.
    @Published private(set) var isManualAdHocRecording = false
    /// Temporary system-audio capture override for muted webinars/online lectures; resets automatically when stopped.
    private var manualSystemAudioOverride = false
    @Published private(set) var isManualSystemAudioOverrideActive = false
    /// Temporary microphone mute during dual-track calls ("闭麦听会：仅录电脑声音"); resets automatically when call ends.
    @Published private(set) var isCallMicMuted = false
    /// Hardware input mute state reported by CoreAudio (`kAudioDevicePropertyMute`).
    @Published private(set) var isHardwareInputMuted = false

    var isEffectiveCallMicMuted: Bool {
        isSystemAudioActive && (isCallMicMuted || isHardwareInputMuted)
    }

    private var hotkey: GlobalHotkey?
    private var timers: [Timer] = []
    private var freshnessTimer: Timer?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var deviceChangeWork: DispatchWorkItem?
    private var isScreenLocked = false
    private var screenLockHoldActive = false
    private var lastSpeechLevelAt: Date = .distantPast
    private static let screenLockQuietGraceSeconds: TimeInterval = 120

    private var shutDown = false
    /// A start or stop is in flight; whatever is wanted is reconciled once it is done.
    private var busy = false
    /// Restarts asked for, and served by a stop so far.
    private var restartsRequested = 0
    private var restartsServed = 0
    /// Why storage needs recording stopped; nil while recording may go on.
    private var storageHold: String?
    private var sleeping = false
    private var stoppingForUser = false
    private var nextAttemptAt = Date.distantPast
    /// Starts in a row that were followed by a recorder error; sets the growing pause.
    private var failureStreak = 0
    /// The watchdog stays quiet this long after a start.
    private var graceUntil = Date.distantPast
    private var lastRestartAt = Date.distantPast
    private var lastFailureLogged: String?
    private var lastErrorLogged: String?
    private var lastErrorLoggedAt = Date.distantPast
    private var lastDropLogged = Date.distantPast
    private var deviceKey = ""
    private var housekeepingDay = ""

    init(store: Store, settingsStore: SettingsStore, verification: AppEnvironment.Overrides = .none) {
        self.store = store
        self.settingsStore = settingsStore
        self.verification = verification
        let settings = settingsStore.load()
        self.settings = settings
        recorder = AudioRecorder(options: .init(
            outputDirectory: StorageLayout.defaultRecordingsDirectory,
            chunkSeconds: verification.chunkSeconds ?? Double(settings.chunkSeconds)
        ))
        session = CaptureSession(recorder: recorder)
        let tap = SystemAudioTap(mixer: recorder.systemAudioMixer)
        systemAudioTap = tap
        systemAudio = SystemAudioController(tap: tap)
        housekeeper = Housekeeper(store: store)
        storage = StorageCoordinator(
            primary: settings.primaryLocation,
            stagingLimitBytes: settings.stagingLimitBytes,
            diskGuard: settings.diskGuard,
            probing: Self.makeProbing(verification)
        )
        recorder.onEvent = { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        recorder.onLevel = { [weak self] dBFS in
            Task { @MainActor in self?.pushLevel(dBFS) }
        }
        recorder.onSystemLevel = { [weak self] peak, hasSignal in
            Task { @MainActor in self?.meter.pushSystem(peak: peak, hasSignal: hasSignal) }
        }
        recorder.chunkDirectory = { [weak storage] startMS in storage?.dayDirectory(forMS: startMS) }
        storage.onEvent = { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
    }

    // MARK: - Shown in the menu

    var statusSymbol: String {
        switch status {
        case .idle, .standby: return "ear"
        case .recording: return "record.circle.fill"
        case .paused, .failed: return "exclamationmark.triangle.fill"
        }
    }

    var headline: String {
        switch status {
        case .idle:
            if settings.recordingMode == .meetingsOnly && !wantsRecording {
                return "已暂停监听"
            }
            return wantsRecording ? "正在开始" : "已暂停"
        case .standby:
            return "等待通话中"
        case .recording:
            if isManualAdHocRecording {
                return isManualSystemAudioOverrideActive ? "线上讲座录制中" : "临时录音中"
            }
            return "录音中"
        case .paused:
            return "已自动暂停"
        case .failed:
            return "无法录音"
        }
    }

    /// The one-line reason under the headline, if there is one.
    var statusDetail: String? {
        switch status {
        case .idle, .standby, .recording: return nil
        case .paused(let reason), .failed(let reason): return reason
        }
    }

    var storageLine: String {
        switch storageStatus.route {
        case .primary: return "存到：\(storageStatus.primaryName)"
        case .staging: return "暂存到本机：\(storageStatus.primaryProblem ?? "存储位置不可用")"
        case .paused(let reason): return reason
        }
    }

    var currentStoragePath: String {
        (storageStatus.primaryURL ?? settings.primaryLocation.resolve() ?? StorageLayout.defaultRecordingsDirectory).path
    }

    var todayLabel: String { DayTime.durationString(ms: Int64(todaySeconds * 1000)) }

    /// Compact HH:mm:ss timer for the sidebar recording capsule.
    var todayClockLabel: String {
        let total = max(0, Int(todaySeconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return String(format: "%02d:%02d:%02d", h, m, s)
    }

    /// Compact HH:mm label for the menu bar strip.
    var menuBarTimeLabel: String {
        let total = max(0, Int(todaySeconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        return String(format: "%02d:%02d", h, m)
    }

    /// Concise device name for the menu bar capsule: shows active recording mic when recording,
    /// otherwise reflects the user's selected/default mic immediately (never a stale old device).
    var displayedInputName: String {
        if status == .recording, !deviceName.isEmpty {
            return deviceName
        }
        if let uid = settings.inputDeviceUID {
            if let live = inputDevices.first(where: { $0.uid == uid }) {
                return live.name
            }
            return settings.inputDeviceName ?? "指定麦克风"
        }
        return AudioDevices.preferredAutomaticInput(from: inputDevices)?.name
            ?? (deviceName.isEmpty ? "选择收音设备" : deviceName)
    }

    var selectedInputLabel: String {
        if let uid = settings.inputDeviceUID {
            if let live = inputDevices.first(where: { $0.uid == uid }) {
                return live.name
            }
            return (settings.inputDeviceName ?? "指定麦克风") + "（未连接）"
        }
        let autoPicked = AudioDevices.preferredAutomaticInput(from: inputDevices)?.name ?? AudioDevices.defaultInputName
        return "跟随系统默认（\(autoPicked)）"
    }

    var isUsingFallbackInput: Bool {
        guard let uid = settings.inputDeviceUID else { return false }
        return !inputDevices.contains(where: { $0.uid == uid })
    }

    func refreshInputDevices() {
        maintenanceQueue.async { [weak self] in
            let devices = AudioDevices.inputs()
            Task { @MainActor [weak self] in
                guard let self, self.inputDevices != devices else { return }
                self.inputDevices = devices
            }
        }
    }

    func selectInputDevice(uid: String?, name: String?) {
        updateSettings {
            $0.inputDeviceUID = uid
            $0.inputDeviceName = name
        }
    }

    var defaultSkillMarkdown: String {
        let recordingsDir = storageStatus.primaryURL ?? settings.primaryLocation.resolve()
        return SkillExporter.renderSkillMarkdown(
            config: .init(dataDirectory: StorageLayout.applicationSupportDirectory, recordingsDirectory: recordingsDir)
        )
    }

    var activeSkillMarkdown: String {
        settings.customSkillMarkdown ?? defaultSkillMarkdown
    }

    var hasCustomSkillMarkdown: Bool {
        settings.customSkillMarkdown != nil
    }

    func saveCustomSkillMarkdown(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || text == defaultSkillMarkdown {
            updateSettings { $0.customSkillMarkdown = nil }
        } else {
            updateSettings { $0.customSkillMarkdown = text }
        }
    }

    func resetSkillMarkdownToDefault() {
        updateSettings { $0.customSkillMarkdown = nil }
    }

    func openMicrophonePrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    func openSystemSoundSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    func openSystemAudioPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func setRecordingMode(_ mode: RecordingMode) {
        let previous = settings.recordingMode
        guard previous != mode else { return }
        settings.recordingMode = mode
        manualOverrideRecording = false
        isManualAdHocRecording = false
        manualSystemAudioOverride = false
        isManualSystemAudioOverrideActive = false
        var shouldProbeSystemAudio = false
        if mode == .meetingsOnly {
            if settings.systemAudioMode == .off {
                settings.systemAudioMode = .autoInMeeting
                if activeMeeting == nil {
                    shouldProbeSystemAudio = true
                }
            }
            wantsRecording = true
        }
        // Optimistic immediate UI transition so switching tabs updates in a single frame.
        applyOptimisticModeStatus(for: mode)

        let updatedSettings = settings
        let settingsStore = settingsStore
        maintenanceQueue.async {
            try? settingsStore.save(updatedSettings)
        }
        onSettingsChanged?(settings)
        if mode == .meetingsOnly {
            log(.settingsChanged, "已切换到「仅通话/开会时自动录」模式")
        } else {
            log(.settingsChanged, "已切换到「全天持续录音」模式")
        }
        reconcileScreenLockHold()
        reconcile()
        reconcileSystemAudio()
        if shouldProbeSystemAudio {
            testAndAuthorizeSystemAudio()
        }
    }

    private func applyOptimisticModeStatus(for mode: RecordingMode) {
        guard storageHold == nil, !sleeping else { return }
        switch mode {
        case .meetingsOnly:
            if wantsRecording && activeMeeting == nil {
                status = .standby
                meter.clear(stalled: false)
            } else if !wantsRecording {
                status = .idle
                meter.clear(stalled: false)
            }
        case .continuous:
            if wantsRecording {
                let auth = AVCaptureDevice.authorizationStatus(for: .audio)
                if auth != .denied && auth != .restricted {
                    status = .recording
                }
            } else {
                status = .idle
                meter.clear(stalled: false)
            }
        }
    }

    func setSystemAudioMode(_ mode: SystemAudioMode) {
        let previous = settings.systemAudioMode
        guard previous != mode else { return }
        settings.systemAudioMode = mode
        let updatedSettings = settings
        let settingsStore = settingsStore
        maintenanceQueue.async {
            try? settingsStore.save(updatedSettings)
        }
        onSettingsChanged?(settings)
        reconcileSystemAudio()
        if previous == .off, mode == .autoInMeeting, activeMeeting == nil {
            testAndAuthorizeSystemAudio()
        }
    }

    private func markSystemAudioVerified() {
        guard !hasVerifiedSystemAudio else { return }
        hasVerifiedSystemAudio = true
        UserDefaults.standard.set(true, forKey: "aear.hasVerifiedSystemAudio")
    }

    func testAndAuthorizeSystemAudio() {
        guard !isTestingSystemAudio else { return }
        isTestingSystemAudio = true
        systemAudioTestMessage = nil
        if systemAudioTap.isRunning {
            let hasSignal = recorder.systemAudioMixer.hasNonZeroAudio
            isTestingSystemAudio = false
            markSystemAudioVerified()
            systemAudioTestMessage = hasSignal
                ? "已确认收到系统声音，双轨录制正常工作"
                : "系统声音采集已开启，当前没有其它软件正在播放声音；对方讲话或播放音频时会自动录到右声道（若通话时仍无对方声音，请检查「仅系统音频录制」权限）"
            return
        }
        Task {
            do {
                let hasSignal = try await SystemAudioTap.probePermissionAndSignal(durationSeconds: 1.5)
                systemAudioError = nil
                markSystemAudioVerified()
                systemAudioTestMessage = hasSignal
                    ? "已授权并收到电脑系统声音，双轨通话录制已就绪"
                    : "系统音频采集已就绪（当前暂无软件正在放音；如未曾弹窗授权，请点右侧「打开隐私设置」确认已开启 A-ear 的「仅系统音频录制」）"
            } catch {
                systemAudioError = error.localizedDescription
                systemAudioTestMessage = error.localizedDescription
            }
            isTestingSystemAudio = false
        }
    }

    private var currentMeetingContextLabel: String? {
        if let meeting = activeMeeting {
            return meeting.app.displayName
        }
        if manualSystemAudioOverride {
            return "线上讲座"
        }
        return nil
    }

    private func desiredSystemAudioScope(assumingRecording: Bool = false) -> SystemAudioTap.Scope? {
        let activeCapture = assumingRecording || (status == .recording && recorder.isRecording)
        guard activeCapture else { return nil }
        if manualSystemAudioOverride {
            return .filteredCalls(excludeIdleBrowsers: false)
        }
        switch settings.systemAudioMode {
        case .off:
            return nil
        case .always:
            return .filteredCalls(excludeIdleBrowsers: false)
        case .autoInMeeting:
            if let meeting = activeMeeting {
                return .filteredCalls(excludeIdleBrowsers: meeting.app != .otherCall)
            }
            return nil
        }
    }

    func reconcileSystemAudio() {
        recorder.activeMeetingLabel = currentMeetingContextLabel
        systemAudioGeneration &+= 1
        let generation = systemAudioGeneration

        let desiredScope = desiredSystemAudioScope(assumingRecording: false)

        if desiredScope == nil {
            meter.clearSystem()
            isSystemAudioActive = false
            systemAudioError = nil
            if isCallMicMuted || isHardwareInputMuted || recorder.isMicrophoneMuted {
                isCallMicMuted = false
                isHardwareInputMuted = false
                recorder.isMicrophoneMuted = false
            }
        }

        let controller = systemAudio
        Task { [weak self] in
            if let scope = desiredScope {
                do {
                    try await controller.start(scope: scope)
                    await MainActor.run { [weak self] in
                        guard let self, self.systemAudioGeneration == generation else { return }
                        self.isSystemAudioActive = true
                        self.systemAudioError = nil
                        self.markSystemAudioVerified()
                    }
                } catch {
                    await MainActor.run { [weak self] in
                        guard let self, self.systemAudioGeneration == generation else { return }
                        self.isSystemAudioActive = false
                        self.systemAudioError = error.localizedDescription
                        self.logProblem("系统声音录制失败：\(error.localizedDescription)")
                    }
                }
            } else {
                await controller.stop()
            }
        }
    }

    /// Toggles one-click microphone mute during dual-track calls ("闭麦听会"), keeping computer audio recording cleanly.
    func toggleCallMicMute() {
        isCallMicMuted.toggle()
        recorder.isMicrophoneMuted = isCallMicMuted || isHardwareInputMuted
        if isCallMicMuted || isHardwareInputMuted {
            meter.push(normalized: 0)
            log(.settingsChanged, "已开启闭麦听会（仅录制电脑声音，屏蔽麦克风环境音）")
        } else {
            log(.settingsChanged, "已恢复双轨收音（同时录制麦克风与电脑声音）")
        }
    }

    private func pushLevel(_ dBFS: Float) {
        guard status == .recording else {
            meter.clear(stalled: false)
            return
        }
        lastLevelAt = Date()
        if isEffectiveCallMicMuted {
            meter.push(normalized: 0)
            return
        }
        if dBFS > -42 {
            lastSpeechLevelAt = lastLevelAt
        }
        let normalized = min(max((dBFS + 66) / 56, 0.05), 1.0)
        meter.push(normalized: normalized)
    }

    /// Clears stale meter readings when audio stops arriving and surfaces a stalled-mic state.
    private func checkLevelFreshness() {
        guard status == .recording else {
            meter.clear(stalled: false)
            return
        }
        if isSystemAudioActive {
            let activeID = UInt32(deviceKey) ?? AudioDevices.defaultInputID
            let hwMuted = activeID.map(AudioDevices.isInputMuted) ?? false
            if hwMuted != isHardwareInputMuted {
                isHardwareInputMuted = hwMuted
                recorder.isMicrophoneMuted = isCallMicMuted || hwMuted
                if hwMuted || isCallMicMuted {
                    meter.push(normalized: 0)
                }
            }
        }
        let silentFor = Date().timeIntervalSince(lastLevelAt)
        if silentFor > 1.5 {
            let stalled = !sleeping && !recorder.isReceivingAudio && silentFor > 4
            meter.clear(stalled: stalled || meter.isAudioStalled)
        }
    }

    // MARK: - Lifecycle

    /// Recovers what a crash left behind, applies the settings, and starts if wanted.
    func launch() {
        reloadEvents()
        var initial = settings
        if initial.storageLocation == nil, let folder = verification.externalFolder {
            try? StorageLayout.ensureDirectory(folder)
            initial.storageLocation = try? StorageLocation.folder(url: folder)
        }
        let roots = Self.recoveryRoots(for: initial.primaryLocation)
        let store = store
        let shouldLoadLanCode = initial.lanSyncEnabled
        maintenanceQueue.async {
            let pairingCode = shouldLoadLanCode ? LanSecurity.loadOrCreatePairingCode() : ""
            let recovered = Self.recoverLeftovers(in: roots)
            let repaired = ChunkIndexRepair.repair(store: store, roots: roots, inspect: ChunkFile.durationMS(of:))
            Task { @MainActor in
                self.lanPairingCode = pairingCode
                self.finishedLaunch(initial: initial, recovered: recovered, repaired: repaired)
            }
        }
    }

    private func finishedLaunch(initial: AppSettings, recovered: Int, repaired: ChunkIndexRepair.Outcome) {
        refreshInputDevices()
        if recovered > 0 { log(.recovered, "补压了 \(recovered) 块上次没写完的录音") }
        if !repaired.added.isEmpty { log(.recovered, "索引补上了 \(repaired.added.count) 块录音") }
        if !repaired.missing.isEmpty { log(.error, "\(repaired.missing.count) 块录音的文件找不到了（可能被手动删除）") }
        applySettings(initial, previous: nil)
        observeSystem()
        // Look at the disks before the first chunk, so it starts in the right place. The same
        // look runs the day's housekeeping, which is why housekeepingDay is still unset.
        storageChecked(storage.refresh())
        if initial.recordingMode == .continuous, initial.recordingSchedule.enabled {
            let activeNow = initial.recordingSchedule.isActive(at: Date())
            lastScheduleActive = activeNow
            wantsRecording = activeNow && initial.startRecordingAtLaunch
            if !activeNow {
                log(.stopped, "当前不在定时录音时段（\(initial.recordingSchedule.summaryText)），等待自动开启")
            }
        } else {
            lastScheduleActive = nil
            wantsRecording = initial.startRecordingAtLaunch
        }
        reconcile()
        // Chunks left over from an earlier run may still be waiting for transcription.
        onChunkIndexed?()
        if let exitAfter = verification.exitAfter {
            DispatchQueue.main.asyncAfter(deadline: .now() + exitAfter) { [weak self] in self?.retire() }
        }
    }

    /// Stops cleanly: the last chunk is sealed and compressed before this returns.
    func shutdown() {
        guard !shutDown else { return }
        shutDown = true
        wantsRecording = false
        timers.forEach { $0.invalidate() }
        timers = []
        freshnessTimer?.invalidate()
        freshnessTimer = nil
        workspaceObservers.forEach { NotificationCenter.default.removeObserver($0) }
        workspaceObservers = []
        distributedObservers.forEach { DistributedNotificationCenter.default().removeObserver($0) }
        distributedObservers = []
        deviceChangeWork?.cancel()
        meetingDetector.stop()
        systemAudioTap.stop()
        isCallMicMuted = false
        isHardwareInputMuted = false
        recorder.isMicrophoneMuted = false
        lanSyncServer?.stop()
        lanSyncServer = nil
        deviceObserver.stop()
        hotkey?.unregister()
        hotkey = nil
        let wasRecording = recorder.isRecording
        recorder.stop(waitForCompression: true)
        if wasRecording { log(.stopped, deviceName) }
        keepAwake.end()
    }

    /// Ends a verification run, giving the last chunk a moment to be indexed.
    private func retire() {
        wantsRecording = false
        shutdown()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { exit(0) }
    }

    private func observeSystem() {
        let center = NotificationCenter.default
        let workspace = NSWorkspace.shared.notificationCenter
        workspaceObservers = [
            workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.wentToSleep() }
            },
            workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.wokeUp() }
            },
            center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.shutdown() }
            },
        ]
        let distributed = DistributedNotificationCenter.default()
        distributedObservers = [
            distributed.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.isScreenLocked = true
                    self.reconcileScreenLockHold()
                }
            },
            distributed.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.isScreenLocked = false
                    self.reconcileScreenLockHold()
                }
            },
        ]
        timers = [
            Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.watchdogTick() }
            },
            Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.pollICloudInbox() }
            },
            Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.maintenance() }
            },
        ]
        updateFreshnessTimer()
        deviceObserver.start { [weak self] in
            Task { @MainActor in self?.inputDevicesChanged() }
        }
        meetingDetector.start { [weak self] meeting in
            Task { @MainActor in
                guard let self else { return }
                let hadMeeting = self.activeMeeting != nil
                let previousApp = self.activeMeeting?.app
                self.activeMeeting = meeting
                let hasMeeting = meeting != nil
                self.callActiveState.set(hasMeeting)
                if hadMeeting != hasMeeting {
                    self.onActiveMeetingChanged?(hasMeeting)
                }
                self.reconcileScreenLockHold()
                self.reconcile()
                self.reconcileSystemAudio()
                if let meeting, previousApp != meeting.app, self.settings.systemAudioMode == .autoInMeeting {
                    self.log(.recovered, "检测到「\(meeting.app.displayName)」通话，已切换双轨录制（左轨「我」/ 右轨「对方」）")
                } else if hadMeeting, meeting == nil {
                    self.onCallEnded?()
                }
            }
        }
        startLanSyncServer()
        pollICloudInbox()
    }

    // MARK: - What the user asks for

    func toggle() {
        if settings.recordingMode == .meetingsOnly {
            switch status {
            case .recording:
                if manualOverrideRecording {
                    manualOverrideRecording = false
                    isManualAdHocRecording = false
                    manualSystemAudioOverride = false
                    isManualSystemAudioOverrideActive = false
                    stoppingForUser = true
                    if storageHold == nil && !sleeping && activeMeeting == nil && wantsRecording {
                        status = .standby
                        meter.clear(stalled: false)
                    }
                    reconcile()
                    reconcileSystemAudio()
                } else {
                    pauseByUser()
                }
            case .standby:
                pauseByUser()
            case .idle, .paused, .failed:
                resumeByUser()
            }
            return
        }
        if wantsRecording { pauseByUser() } else { resumeByUser() }
    }

    enum MenuBarMode: Equatable {
        case continuous
        case meetingsOnly
        case paused
    }

    var activeMenuBarMode: MenuBarMode {
        guard wantsRecording else { return .paused }
        return settings.recordingMode == .continuous ? .continuous : .meetingsOnly
    }

    func setMenuBarMode(_ target: MenuBarMode) {
        switch target {
        case .paused:
            pauseByUser()
        case .continuous:
            if settings.recordingMode != .continuous {
                wantsRecording = true
                setRecordingMode(.continuous)
            } else if !wantsRecording {
                resumeByUser()
            }
        case .meetingsOnly:
            if settings.recordingMode != .meetingsOnly {
                setRecordingMode(.meetingsOnly)
            } else if manualOverrideRecording {
                manualOverrideRecording = false
                isManualAdHocRecording = false
                manualSystemAudioOverride = false
                isManualSystemAudioOverrideActive = false
                stoppingForUser = true
                if storageHold == nil && !sleeping && activeMeeting == nil && wantsRecording {
                    status = .standby
                    meter.clear(stalled: false)
                }
                reconcileScreenLockHold()
                reconcile()
                reconcileSystemAudio()
            } else if !wantsRecording {
                resumeByUser()
            }
        }
    }

    /// One-click toggle for manual computer-audio capture (e.g. muted webinars/videos) from the menu bar.
    func toggleManualSystemAudio() {
        if isManualSystemAudioOverrideActive {
            if isManualAdHocRecording {
                manualOverrideRecording = false
                isManualAdHocRecording = false
                manualSystemAudioOverride = false
                isManualSystemAudioOverrideActive = false
                stoppingForUser = true
                if storageHold == nil && !sleeping && activeMeeting == nil {
                    status = (wantsRecording && settings.recordingMode == .meetingsOnly) ? .standby : .idle
                    meter.clear(stalled: false)
                }
                reconcileScreenLockHold()
                reconcile()
                reconcileSystemAudio()
            } else {
                setManualSystemAudioOverride(false)
            }
        } else {
            if status == .recording {
                setManualSystemAudioOverride(true)
            } else if settings.recordingMode == .continuous {
                resumeByUser()
                setManualSystemAudioOverride(true)
            } else {
                startManualRecording(includeSystemAudio: true)
            }
        }
    }

    /// Starts an ad-hoc manual recording while in meetings-only standby mode, returning to
    /// call monitoring automatically once stopped. Set `includeSystemAudio` for muted webinars/lectures.
    func startManualRecording(includeSystemAudio: Bool = false) {
        let auth = AVCaptureDevice.authorizationStatus(for: .audio)
        if auth == .denied || auth == .restricted {
            status = .failed(reason: "未获得麦克风权限，请在「系统设置 → 隐私与安全性 → 麦克风」中勾选 A-ear")
            presentMicrophonePermissionAlert()
            return
        }
        manualOverrideRecording = true
        isManualAdHocRecording = true
        manualSystemAudioOverride = includeSystemAudio
        isManualSystemAudioOverrideActive = includeSystemAudio
        wantsRecording = true
        nextAttemptAt = .distantPast
        if storageHold == nil && !sleeping {
            status = .recording
        }
        reconcileScreenLockHold()
        reconcile()
        reconcileSystemAudio()
    }

    /// Toggles temporary filtered system-audio capture (e.g. muted online lectures) without changing
    /// persistent `systemAudioMode` to `.always`.
    func setManualSystemAudioOverride(_ enabled: Bool) {
        guard manualSystemAudioOverride != enabled else { return }
        manualSystemAudioOverride = enabled
        isManualSystemAudioOverrideActive = enabled
        log(.settingsChanged, enabled ? "已临时开启线上讲座双轨收音" : "已结束线上讲座双轨收音")
        reconcileScreenLockHold()
        reconcileSystemAudio()
    }

    func pauseByUser() {
        wantsRecording = false
        manualOverrideRecording = false
        isManualAdHocRecording = false
        manualSystemAudioOverride = false
        isManualSystemAudioOverrideActive = false
        stoppingForUser = true
        nextAttemptAt = .distantPast
        if storageHold == nil && !sleeping {
            status = .idle
            meter.clear(stalled: false)
        }
        reconcileScreenLockHold()
        reconcile()
        reconcileSystemAudio()
    }

    func resumeByUser() {
        let auth = AVCaptureDevice.authorizationStatus(for: .audio)
        if auth == .denied || auth == .restricted {
            wantsRecording = true
            status = .failed(reason: "未获得麦克风权限，请在「系统设置 → 隐私与安全性 → 麦克风」中勾选 A-ear")
            presentMicrophonePermissionAlert()
            return
        }
        wantsRecording = true
        nextAttemptAt = .distantPast
        if let storageHold {
            problem = "暂时不能录音：\(storageHold)"
        } else if !sleeping {
            status = (settings.recordingMode == .meetingsOnly && activeMeeting == nil && !manualOverrideRecording)
                ? .standby
                : .recording
        }
        reconcile()
    }

    private func presentMicrophonePermissionAlert() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "A-ear 需要麦克风权限才能开始录音"
        alert.informativeText = "请在「系统设置 → 隐私与安全性 → 麦克风」中打开 A-ear 开关（如果列表中已勾选，请先关闭再重新打开一次）。授权后将自动开始录音。"
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "稍后")
        if alert.runModal() == .alertFirstButtonReturn {
            openMicrophonePrivacySettings()
        }
    }

    func updateSettings(_ change: (inout AppSettings) -> Void) {
        var next = settings
        change(&next)
        guard next != settings else { return }
        // The login item is the one setting the system has to agree to.
        if next.startAtLogin != settings.startAtLogin {
            do {
                try LoginItem.setEnabled(next.startAtLogin)
            } catch {
                problem = "登录项没能设置：\(error.localizedDescription)"
                log(.loginItem, problem!)
                return
            }
            log(.loginItem, next.startAtLogin ? "登录 Mac 时自动启动 A-ear" : "不再自动启动")
        }
        applySettings(next, previous: settings)
    }

    /// Asks for a folder and makes it the storage location after checking it can be written to.
    func chooseStorageLocation() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "选择为存储位置"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        useStorageFolder(url)
    }

    func useStorageFolder(_ url: URL) {
        do {
            try StorageLayout.ensureDirectory(url)
            let location = try StorageLocation.folder(url: url)
            guard let decision = confirmMigrationIfNeeded(to: url) else { return }
            updateSettings { $0.storageLocation = location }
            if decision {
                migrateExistingRecordings(to: url)
            }
        } catch {
            problem = error.localizedDescription
            log(.error, "存储位置不能用：\(error.localizedDescription)")
        }
    }

    func useDefaultStorageLocation() {
        let target = StorageLayout.defaultRecordingsDirectory
        try? StorageLayout.ensureDirectory(target)
        guard let decision = confirmMigrationIfNeeded(to: target) else { return }
        updateSettings { $0.storageLocation = nil }
        if decision {
            migrateExistingRecordings(to: target)
        }
    }

    /// Returns true to migrate existing recordings, false to keep them in place, or nil if cancelled.
    private func confirmMigrationIfNeeded(to destination: URL) -> Bool? {
        let summary = StagingMover.migratableSummary(store: store, excluding: destination)
        guard summary.count > 0 else { return false }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "是否一并迁移已有录音？"
        alert.informativeText = "当前有 \(summary.count) 块已有录音（约 \(ByteSize.string(summary.bytes))）。\n\n迁移会先完整拷贝并校验大小，确认无误更新索引后再删除旧文件；如选择「仅对新录音生效」，旧录音留在原位置，依然可以正常回听。"
        alert.addButton(withTitle: "一并迁移已有录音")
        alert.addButton(withTitle: "仅对新录音生效")
        alert.addButton(withTitle: "取消")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return true
        case .alertSecondButtonReturn: return false
        default: return nil
        }
    }

    private func migrateExistingRecordings(to destination: URL) {
        isMigrating = true
        migrationStatusMessage = nil
        let store = store
        maintenanceQueue.async {
            let outcome = StagingMover.moveAllKept(store: store, to: destination)
            Task { @MainActor in
                self.isMigrating = false
                if outcome.failed.isEmpty {
                    self.migrationStatusMessage = "已迁移 \(outcome.moved.count) 块已有录音到新位置"
                    self.log(.stagedMoved, self.migrationStatusMessage!)
                } else {
                    self.migrationStatusMessage = "已迁移 \(outcome.moved.count) 块，\(outcome.failed.count) 块迁移失败（原文件已保留）"
                    self.logProblem(self.migrationStatusMessage!)
                }
            }
        }
    }

    func revealStorageLocation() {
        let folder = storageStatus.primaryURL ?? settings.primaryLocation.resolve() ?? StorageLayout.defaultRecordingsDirectory
        try? StorageLayout.ensureDirectory(folder)
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }

    func revealTranscriptsDirectory() {
        let folder = StorageLayout.transcriptsDirectory
        try? StorageLayout.ensureDirectory(folder)
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }

    /// Exports the `a-ear` Agent Skill (`SKILL.md` + `scripts/aear_read.py`) into a user-chosen folder.
    func exportSkillToFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "导出到这里"
        panel.message = "将在此文件夹中创建 a-ear 技能目录（包含 SKILL.md 和只读查询脚本）"
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        let target = parent.lastPathComponent == SkillExporter.skillName
            ? parent
            : parent.appendingPathComponent(SkillExporter.skillName, isDirectory: true)
        exportSkill(to: target, revealInFinder: true)
    }

    /// Installs the `a-ear` Agent Skill into `~/.agents/skills/a-ear`.
    func installSkillToDefaultLocation() {
        exportSkill(to: SkillExporter.defaultInstallDirectory, revealInFinder: false)
    }

    private func exportSkill(to destination: URL, revealInFinder: Bool) {
        let recordingsDir = storageStatus.primaryURL ?? settings.primaryLocation.resolve()
        try? RuntimePaths.write(recordingsDirectory: recordingsDir)
        _ = try? DayExporter.syncAllDays(from: store)
        do {
            let output = try SkillExporter.export(
                to: destination,
                config: .init(
                    dataDirectory: StorageLayout.applicationSupportDirectory,
                    recordingsDirectory: recordingsDir,
                    customSkillMarkdown: settings.customSkillMarkdown
                )
            )
            skillStatusMessage = "已导出 Skill 到：\(output.directory.path)"
            log(.settingsChanged, "已导出 Agent Skill：\(output.directory.path)")
            if revealInFinder {
                NSWorkspace.shared.activateFileViewerSelecting([output.directory])
            }
        } catch {
            skillStatusMessage = "导出 Skill 失败：\(error.localizedDescription)"
            log(.error, skillStatusMessage!)
        }
    }

    func revealTodaysRecordings() {
        var folder = StorageLayout.dayDirectory(root: StorageLayout.stagingDirectory, day: DayTime.dayKey(for: Date()))
        if case .primary(let url) = storageStatus.route {
            folder = StorageLayout.dayDirectory(root: url, day: DayTime.dayKey(for: Date()))
        }
        try? StorageLayout.ensureDirectory(folder)
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }

    // MARK: - Settings

    private func applySettings(_ next: AppSettings, previous: AppSettings?) {
        settings = next
        do {
            try settingsStore.save(next)
        } catch {
            problem = "设置没能保存：\(error.localizedDescription)"
        }
        let storageChanged = previous.map {
            $0.primaryLocation != next.primaryLocation || $0.stagingLimitBytes != next.stagingLimitBytes || $0.diskGuard != next.diskGuard
        } ?? true
        if storageChanged {
            storage.update(primary: next.primaryLocation, stagingLimitBytes: next.stagingLimitBytes, diskGuard: next.diskGuard)
            // At launch the first look is taken right after, in one go.
            if previous != nil { maintenance() }
        }
        if previous?.hotkey != next.hotkey { registerHotkey() }
        if previous != nil, previous?.lanSyncEnabled != next.lanSyncEnabled { reconcileLanSyncServer() }
        if previous != nil, previous?.recordingSchedule != next.recordingSchedule, next.recordingMode == .continuous {
            applyScheduleChange(next.recordingSchedule)
        }
        if previous != nil, previous?.pauseOnScreenLock != next.pauseOnScreenLock {
            reconcileScreenLockHold()
        }
        onSettingsChanged?(next)
        guard let previous else { return }
        if previous.inputDeviceUID != next.inputDeviceUID {
            refreshInputDevices()
            let chosenLabel = next.inputDeviceName ?? "跟随系统默认"
            log(.deviceChanged, "切换收音设备：\(chosenLabel)")
            let newKey = effectiveDeviceKey
            let sameLiveDevice = (status == .recording && !newKey.isEmpty && newKey == deviceKey)
            deviceKey = newKey
            lastFailureLogged = nil
            nextAttemptAt = .distantPast
            // Avoid tearing down an active Bluetooth capture session if both choices resolve to the exact same mic.
            if !sameLiveDevice {
                requestRestart()
                reconcile()
            }
        } else if previous.primaryLocation != next.primaryLocation {
            log(.settingsChanged, "存储位置：\(next.storageLocation == nil ? "默认位置" : next.storageLocation?.resolve()?.path ?? "自定义位置")")
        } else if previous.retention != next.retention {
            log(.settingsChanged, "录音保留 \(next.retention.label())")
            // A shorter period takes effect now, not tomorrow.
            housekeepingDay = ""
            runRetentionIfNeeded()
        }
    }

    private func registerHotkey() {
        hotkey?.unregister()
        hotkey = nil
        let binding = settings.hotkey ?? .toggleRecording
        let candidate = GlobalHotkey(binding: binding)
        guard candidate.register(action: { [weak self] in
            Task { @MainActor in self?.toggle() }
        }) else {
            problem = "全局快捷键 \(binding.label) 被其他程序占用了"
            log(.error, problem!)
            return
        }
        hotkey = candidate
    }

    // MARK: - Keeping recorder and storage in step

    private enum Operation {
        case start
        case stop
    }

    /// Brings the recorder in line with what is wanted: one step now, the rest when it is done.
    /// Only starting waits for `nextAttemptAt`; stopping is never put off.
    private func reconcile() {
        guard !shutDown, !busy else { return }
        let wantsCapture: Bool
        switch settings.recordingMode {
        case .continuous:
            wantsCapture = wantsRecording
        case .meetingsOnly:
            wantsCapture = (wantsRecording && activeMeeting != nil) || manualOverrideRecording
        }
        let shouldRecord = wantsCapture && storageHold == nil && !sleeping && !screenLockHoldActive
        let isRunning = recorder.isRecording
        if shouldRecord {
            if isRunning, restartsRequested > restartsServed {
                perform(.stop)
            } else if !isRunning, Date() >= nextAttemptAt {
                perform(.start)
            }
        } else if isRunning {
            perform(.stop)
        } else {
            // At rest: show why nothing is running. A start that keeps failing leaves its own
            // reason in place until the next attempt.
            if let storageHold {
                status = .paused(reason: storageHold)
                meter.clear(stalled: false)
            } else if !wantsRecording || sleeping {
                status = .idle
                meter.clear(stalled: false)
            } else if screenLockHoldActive {
                status = .paused(reason: "屏幕已锁定，解锁后自动继续")
                meter.clear(stalled: false)
            } else if settings.recordingMode == .meetingsOnly {
                status = .standby
                meter.clear(stalled: false)
            }
        }
    }

    private func requestRestart() {
        restartsRequested += 1
    }

    private func perform(_ operation: Operation) {
        busy = true
        // This stop serves every restart asked for so far.
        restartsServed = restartsRequested
        recorder.activeMeetingLabel = currentMeetingContextLabel
        let prewarmScope: SystemAudioTap.Scope?
        let prewarmGeneration: UInt64
        if operation == .start {
            prewarmScope = desiredSystemAudioScope(assumingRecording: true)
            if prewarmScope != nil {
                systemAudioGeneration &+= 1
            }
            prewarmGeneration = systemAudioGeneration
        } else {
            prewarmScope = nil
            prewarmGeneration = systemAudioGeneration
        }
        Task {
            let outcome: Result<String, Error>
            switch operation {
            case .start:
                let auth = AVCaptureDevice.authorizationStatus(for: .audio)
                if auth == .notDetermined {
                    let granted = await AVCaptureDevice.requestAccess(for: .audio)
                    if !granted {
                        outcome = .failure(EngineCaptureSource.Failure.cannotStart("未获得麦克风权限，请在「系统设置 → 隐私与安全性 → 麦克风」中勾选 A-ear"))
                        break
                    }
                } else if auth == .denied || auth == .restricted {
                    outcome = .failure(EngineCaptureSource.Failure.cannotStart("未获得麦克风权限，请在「系统设置 → 隐私与安全性 → 麦克风」中勾选 A-ear"))
                    break
                }
                if let scope = prewarmScope {
                    do {
                        try await systemAudio.start(scope: scope)
                        if self.systemAudioGeneration == prewarmGeneration {
                            self.isSystemAudioActive = true
                            self.systemAudioError = nil
                            self.markSystemAudioVerified()
                        }
                    } catch {
                        if self.systemAudioGeneration == prewarmGeneration {
                            self.isSystemAudioActive = false
                            self.systemAudioError = error.localizedDescription
                            self.logProblem("系统声音录制失败：\(error.localizedDescription)")
                        }
                    }
                }
                do {
                    let chosenUID = settings.inputDeviceUID
                    let replayURL = verification.replayFile
                    let name = try await session.start(
                        deviceUID: chosenUID,
                        replayFile: replayURL,
                        onConfigurationChange: { [weak self] in
                            Task { @MainActor in self?.engineConfigurationChanged() }
                        }
                    )
                    outcome = .success(name)
                } catch {
                    if prewarmScope != nil {
                        await systemAudio.stop()
                        self.isSystemAudioActive = false
                    }
                    outcome = .failure(error)
                }
            case .stop:
                await session.stop(waitForCompression: false)
                outcome = .success("")
            }
            self.busy = false
            self.finished(operation, outcome)
            self.reconcile()
        }
    }

    private func makeSource() throws -> CaptureSource {
        if let file = verification.replayFile {
            return try FileCaptureSource(fileURL: file, speed: 1, repeatForever: true)
        }
        let source = EngineCaptureSource(deviceUID: settings.inputDeviceUID)
        source.onConfigurationChange = { [weak self] in
            Task { @MainActor in self?.engineConfigurationChanged() }
        }
        return source
    }

    private func finished(_ operation: Operation, _ outcome: Result<String, Error>) {
        switch (operation, outcome) {
        case (.start, .success(let name)):
            keepAwake.begin(reason: "A-ear 正在录音")
            deviceName = name
            deviceKey = effectiveDeviceKey
            graceUntil = Date().addingTimeInterval(20)
            lastFailureLogged = nil
            failureStreak = 0
            status = .recording
            log(.started, name)
            reconcileSystemAudio()
        case (.start, .failure(let error)):
            keepAwake.end()
            let message = Self.describe(error)
            status = .failed(reason: message)
            meter.clear(stalled: false)
            nextAttemptAt = Date().addingTimeInterval(10)
            if lastFailureLogged != message {
                lastFailureLogged = message
                log(.error, "无法开始录音：\(message)")
            }
        case (.stop, _):
            keepAwake.end()
            if stoppingForUser { log(.pausedByUser, deviceName) }
            stoppingForUser = false
            // Do not clobber optimistic `.recording` if the user switched back to continuous while stop was in flight.
            let shouldCaptureNow: Bool = {
                switch settings.recordingMode {
                case .continuous: return wantsRecording && storageHold == nil && !sleeping && !screenLockHoldActive
                case .meetingsOnly: return ((wantsRecording && activeMeeting != nil) || manualOverrideRecording) && storageHold == nil && !sleeping
                }
            }()
            if shouldCaptureNow {
                break
            }
            if let storageHold {
                status = .paused(reason: storageHold)
                meter.clear(stalled: false)
            } else if !wantsRecording || sleeping {
                status = .idle
                meter.clear(stalled: false)
            } else if screenLockHoldActive {
                status = .paused(reason: "屏幕已锁定，解锁后自动继续")
                meter.clear(stalled: false)
            } else if settings.recordingMode == .meetingsOnly {
                status = .standby
                meter.clear(stalled: false)
            }
        }
    }

    private static func describe(_ error: Error) -> String {
        if let failure = error as? EngineCaptureSource.Failure, case .noInputDevice = failure {
            return "没有麦克风。请连接一个 USB 麦克风或带麦克风的耳机，接上后会自动开始。"
        }
        return error.localizedDescription
    }

    private var effectiveDeviceKey: String {
        if let uid = settings.inputDeviceUID, let chosenID = AudioDevices.deviceID(forUID: uid) {
            return String(chosenID)
        }
        if let autoDevice = AudioDevices.preferredAutomaticInput() {
            return String(autoDevice.deviceID)
        }
        return AudioDevices.defaultInputID.map(String.init) ?? ""
    }

    // MARK: - For other parts of the app

    /// Told whenever a chunk has been indexed, and once after launch, so that transcription
    /// can pick up what is waiting.
    var onChunkIndexed: (@MainActor () -> Void)?

    /// Told the settings each time they change.
    var onSettingsChanged: (@MainActor (AppSettings) -> Void)?

    /// Told when recording stops (pause, sleep, or error), so live ASR stops cleanly.
    var onRecordingStopped: (@MainActor () -> Void)?

    /// Told when an active online call or meeting ends, so pending transcripts settle & auto-summarize promptly.
    var onCallEnded: (@MainActor () -> Void)?

    /// Told whenever an active online call/meeting starts or ends so live captions can activate on demand.
    var onActiveMeetingChanged: (@MainActor (Bool) -> Void)?

    /// Thread-safe provider indicating whether a call/meeting is currently live.
    var isCallActiveProvider: @Sendable () -> Bool {
        let box = callActiveState
        return { box.value }
    }

    /// Connects a live transcriber directly to the recorder's converted 16 kHz PCM stream.
    func setLiveAudioHandlers(
        onChunkStarted: @escaping @Sendable (Int64) -> Void,
        onPCM: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) {
        recorder.onChunkStarted = onChunkStarted
        recorder.onLivePCM = onPCM
    }

    /// Adds to the event log, which other parts of the app share.
    func logEvent(_ kind: EventKind, _ message: String = "") {
        log(kind, message)
    }

    // MARK: - From the recorder

    private func handle(_ event: RecorderEvent) {
        switch event {
        case .chunkSealed(let chunk):
            index(chunk)
        case .backlogDropped(let frames):
            guard Date().timeIntervalSince(lastDropLogged) >= 60 else { return }
            lastDropLogged = Date()
            problem = "磁盘写入跟不上，丢弃了 \(frames) 帧声音"
            log(.droppedAudio, problem!)
        case .error(let message):
            problem = message
            logProblem("录音出错：\(message)")
            // The writer gave up: start over, wherever storage says is safe now. A disk that
            // keeps failing earns a growing pause instead of a restart at every attempt.
            failureStreak += 1
            nextAttemptAt = Date().addingTimeInterval(min(30, pow(2, Double(min(failureStreak, 5)))))
            requestRestart()
            maintenance()
            reconcile()
        case .started:
            reconcileSystemAudio()
        case .stopped:
            reconcileSystemAudio()
            onRecordingStopped?()
        }
    }

    var lanFingerprint: String {
        lanPairingCode.isEmpty ? "----" : LanSecurity.fingerprint(for: lanPairingCode)
    }

    var needsOnboarding: Bool {
        if settings.hasCompletedOnboarding { return false }
        let existingChunks = (try? store.chunkCount()) ?? 0
        return existingChunks == 0
    }

    func completeOnboarding(startRecording: Bool = true) {
        updateSettings { $0.hasCompletedOnboarding = true }
        if startRecording, !wantsRecording {
            resumeByUser()
        }
    }

    func regenerateLanPairingCode() {
        maintenanceQueue.async { [weak self] in
            let fresh = LanSecurity.generatePairingCode()
            KeychainSecret.save(fresh, account: LanSecurity.keychainAccount)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lanPairingCode = fresh
                self.reconcileLanSyncServer()
                self.log(.recovered, "已重新生成局域网配对码（指纹 \(self.lanFingerprint)），旧设备需重新配对")
            }
        }
    }

    private func startLanSyncServer() {
        reconcileLanSyncServer()
    }

    func reconcileLanSyncServer() {
        lanSyncServer?.stop()
        lanSyncServer = nil
        guard settings.lanSyncEnabled else { return }
        if lanPairingCode.isEmpty {
            maintenanceQueue.async { [weak self] in
                let code = LanSecurity.loadOrCreatePairingCode()
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.lanPairingCode = code
                    self.reconcileLanSyncServer()
                }
            }
            return
        }
        let storage = storage
        let stateBox = lanRecordingState
        let server = LanSyncServer(
            pairingCode: lanPairingCode,
            isRecordingProvider: { stateBox.value },
            destinationRoot: { startMS in
                storage.dayDirectory(forMS: startMS)
                    ?? StorageLayout.dayDirectory(root: StorageLayout.defaultRecordingsDirectory, day: DayTime.dayKey(forMS: startMS))
            },
            onChunk: { [weak self] incoming in
                Task { @MainActor [weak self] in
                    self?.indexLanChunk(incoming)
                }
            }
        )
        server.start()
        lanSyncServer = server
    }

    private func pollICloudInbox() {
        guard settings.iCloudInboxEnabled else { return }
        let storage = storage
        maintenanceQueue.async { [weak self] in
            let drained = ICloudInbox.drainReadyItems { startMS in
                storage.dayDirectory(forMS: startMS)
                    ?? StorageLayout.dayDirectory(root: StorageLayout.defaultRecordingsDirectory, day: DayTime.dayKey(forMS: startMS))
            }
            guard !drained.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                for item in drained {
                    self.indexLanChunk(LanSyncServer.IncomingChunk(
                        fileURL: item.fileURL,
                        startMS: item.startMS,
                        durationMS: item.durationMS,
                        day: item.day,
                        deviceName: item.deviceName,
                        byteCount: item.byteCount
                    ))
                }
            }
        }
    }

    private func indexLanChunk(_ incoming: LanSyncServer.IncomingChunk) {
        let existing = (try? store.chunks(onDay: incoming.day)) ?? []
        let resolvedDurationMS: Int64
        if incoming.durationMS <= 1_000, let probed = ChunkFile.durationMS(of: incoming.fileURL) {
            resolvedDurationMS = max(incoming.durationMS, probed, 1_000)
        } else {
            resolvedDurationMS = max(incoming.durationMS, 1_000)
        }

        var overlappedRatio: Double?
        switch LanChunkDeduplicator.evaluate(
            startMS: incoming.startMS,
            durationMS: resolvedDurationMS,
            deviceName: incoming.deviceName,
            existingChunks: existing
        ) {
        case .duplicate:
            try? FileManager.default.removeItem(at: incoming.fileURL)
            return
        case .overlapped(let ratio):
            // Keep overlapping chunks so Mac can transcribe and merge by timestamp, preserving
            // unique hallway phrases or clearer recordings instead of discarding blindly.
            overlappedRatio = ratio
        case .accept:
            break
        }

        var record = ChunkRecord(
            startMS: incoming.startMS,
            durationMS: resolvedDurationMS,
            day: incoming.day,
            filePath: incoming.fileURL.path,
            byteCount: incoming.byteCount,
            deviceName: incoming.deviceName
        )
        do {
            try store.insertChunk(&record)
        } catch {
            logProblem("接收来自 \(incoming.deviceName) 的录音入库失败：\(error.localizedDescription)")
            return
        }
        onChunkIndexed?()
        if incoming.day == DayTime.dayKey(for: Date()) {
            refreshCounters()
        }
        if let overlappedRatio {
            let pct = Int((overlappedRatio * 100).rounded())
            log(.recovered, "已接收 \(incoming.deviceName) 录音（\(DayTime.durationString(ms: resolvedDurationMS))，与已有录音重叠 \(pct)%），转写后将按时间戳整合优化")
        } else {
            log(.recovered, "已接收 \(incoming.deviceName) 录音（\(DayTime.durationString(ms: resolvedDurationMS))），由 Mac 转写")
        }
    }

    private func index(_ chunk: SealedChunk) {
        var record = ChunkRecord(chunk, origin: verification.replayFile == nil ? .recorded : .replay)
        do {
            try store.insertChunk(&record)
        } catch {
            logProblem("录音块没能登记到索引：\(error.localizedDescription)")
            return
        }
        onChunkIndexed?()
        if chunk.day == DayTime.dayKey(for: Date()) {
            refreshCounters()
        }
    }

    // MARK: - From storage

    private func handle(_ event: StorageEvent) {
        let hadHold = storageHold != nil
        switch event {
        case .fellBackToStaging(let reason):
            log(.storageToStaging, "\(reason)，先暂存到本机")
            storageHold = nil
        case .returnedToPrimary(let url):
            log(.storageRestored, "存储位置已恢复：\(url.path)")
            storageHold = nil
            moveStaged(to: url)
        case .paused(let reason):
            log(.pausedByStorage, reason)
            storageHold = reason
        case .resumed:
            storageHold = nil
        }
        if hadHold, storageHold == nil { nextAttemptAt = .distantPast }
        reconcile()
    }

    /// Looks at the disks; called every few minutes and whenever the recorder complains.
    private func maintenance() {
        let storage = storage
        maintenanceQueue.async {
            let status = storage.refresh()
            Task { @MainActor in self.storageChecked(status) }
        }
    }

    private func storageChecked(_ status: StorageStatus) {
        let routeChanged = status.route != storageStatus.route
        let pathChanged = status.primaryURL != storageStatus.primaryURL
        storageStatus = status
        if routeChanged || pathChanged || !FileManager.default.fileExists(atPath: StorageLayout.pathsFileURL.path) {
            try? RuntimePaths.write(recordingsDirectory: status.primaryURL ?? settings.primaryLocation.resolve())
        }
        switch status.route {
        case .paused(let reason):
            storageHold = reason
        case .primary(let url):
            storageHold = nil
            if status.stagingBytes > 0 { moveStaged(to: url) }
        case .staging:
            storageHold = nil
        }
        if routeChanged { nextAttemptAt = .distantPast }
        reconcile()
        runRetentionIfNeeded()
        purgeIfSpaceIsLow(status)
    }

    private func moveStaged(to root: URL) {
        let store = store
        maintenanceQueue.async {
            let outcome = StagingMover.moveStaged(store: store, to: root)
            guard !outcome.moved.isEmpty || !outcome.failed.isEmpty else { return }
            Task { @MainActor in
                if !outcome.moved.isEmpty {
                    self.log(.stagedMoved, "把 \(outcome.moved.count) 块暂存的录音搬回了录音位置")
                }
                for failure in outcome.failed {
                    self.logProblem("暂存的录音搬不回去：\(failure.reason)")
                }
            }
        }
    }

    private func runRetentionIfNeeded() {
        let today = DayTime.dayKey(for: Date())
        guard today != housekeepingDay else { return }
        housekeepingDay = today
        refreshCounters()
        let policy = settings.retention
        let housekeeper = housekeeper
        maintenanceQueue.async {
            let cleanup = (try? housekeeper.expireAudio(policy: policy)) ?? Housekeeper.Cleanup()
            _ = try? housekeeper.pruneMetadata()
            guard cleanup.chunks > 0 else { return }
            Task { @MainActor in
                self.log(.expired, "过了保留期（\(policy.label())），删除了 \(cleanup.chunks) 块录音的音频，文字保留")
            }
        }
    }

    private func purgeIfSpaceIsLow(_ status: StorageStatus) {
        let level = settings.diskGuard.level(freeBytes: status.currentFreeBytes)
        guard level == .low || level == .critical else { return }
        let volume: URL
        switch status.route {
        case .primary(let url): volume = url
        default: volume = StorageLayout.applicationSupportDirectory
        }
        let housekeeper = housekeeper
        let target = settings.diskGuard.lowBytes
        maintenanceQueue.async {
            let count = (try? housekeeper.purgeOldest(freeBytes: { RealVolumeProbing().freeBytes(at: volume) }, targetBytes: target)) ?? 0
            guard count > 0 else { return }
            Task { @MainActor in self.log(.purged, "磁盘空间偏少，删除了最旧的 \(count) 块录音的音频，文字保留") }
        }
    }

    // MARK: - Around the system

    /// Deletes audio files of all historical chunks whose transcription already confirmed no speech.
    func cleanExistingSilentAudio() {
        let store = store
        let housekeeper = housekeeper
        maintenanceQueue.async { [weak self] in
            let kept = (try? store.chunks(withAudio: .kept)) ?? []
            let transcripts = (try? store.transcripts(chunkIDs: kept.map(\.id))) ?? [:]
            let silent = kept.filter { transcripts[$0.id]?.state == .empty }
            guard !silent.isEmpty else {
                Task { @MainActor [weak self] in
                    self?.silentCleanupMessage = "当前没有可清理的历史静音块"
                }
                return
            }
            let cleanup = (try? housekeeper.removeAudio(silent)) ?? Housekeeper.Cleanup()
            let mb = String(format: "%.1f", Double(cleanup.bytes) / 1_048_576.0)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.silentCleanupMessage = "已清理 \(cleanup.chunks) 块历史静音音频，释放约 \(mb) MB"
                self.log(.recovered, self.silentCleanupMessage!)
            }
        }
    }

    private func applyScheduleChange(_ schedule: RecordingSchedule) {
        guard schedule.enabled else {
            lastScheduleActive = nil
            return
        }
        let activeNow = schedule.isActive(at: Date())
        lastScheduleActive = activeNow
        if activeNow, !wantsRecording {
            wantsRecording = true
            nextAttemptAt = .distantPast
            log(.recovered, "已开启定时录音（\(schedule.summaryText)），当前在时段内，自动开始录音")
            reconcile()
        } else if !activeNow, wantsRecording {
            wantsRecording = false
            stoppingForUser = true
            nextAttemptAt = .distantPast
            log(.stopped, "已开启定时录音（\(schedule.summaryText)），当前不在时段内，自动暂停")
            reconcile()
        }
    }

    private func reconcileSchedule() {
        guard settings.recordingMode == .continuous else { return }
        let schedule = settings.recordingSchedule
        guard schedule.enabled else { return }
        let activeNow = schedule.isActive(at: Date())
        defer { lastScheduleActive = activeNow }
        guard let previous = lastScheduleActive, previous != activeNow else { return }
        if activeNow {
            if !wantsRecording {
                wantsRecording = true
                nextAttemptAt = .distantPast
                log(.recovered, "已进入定时录音时段（\(schedule.summaryText)），自动开始录音")
                reconcile()
            }
        } else {
            if wantsRecording {
                wantsRecording = false
                stoppingForUser = true
                nextAttemptAt = .distantPast
                log(.stopped, "定时录音时段已结束（\(schedule.summaryText)），自动暂停录音")
                reconcile()
            }
        }
    }

    private func reconcileScreenLockHold() {
        let shouldHold = settings.recordingMode == .continuous
            && settings.pauseOnScreenLock
            && isScreenLocked
            && activeMeeting == nil
            && !manualOverrideRecording
            && !manualSystemAudioOverride
            && Date().timeIntervalSince(lastSpeechLevelAt) >= Self.screenLockQuietGraceSeconds
        guard shouldHold != screenLockHoldActive else { return }
        screenLockHoldActive = shouldHold
        if shouldHold {
            log(.stopped, "屏幕已锁定且环境安静，自动暂停录音")
        } else {
            nextAttemptAt = .distantPast
            if wantsRecording && !sleeping {
                log(.wake, "屏幕已解锁，继续录音")
            }
        }
        reconcile()
    }

    private func watchdogTick() {
        reconcileSchedule()
        reconcileScreenLockHold()
        guard !busy, Date() >= nextAttemptAt else { return }
        switch status {
        case .recording:
            // A recorder that is running but hears nothing has lost its device.
            guard Date() >= graceUntil, !sleeping, !recorder.isReceivingAudio else { return }
            lastRestartAt = Date()
            meter.clear(stalled: true)
            log(.watchdogRestart, "\(deviceName) 不再送来声音，重新开始录音")
            nextAttemptAt = .distantPast
            requestRestart()
        case .failed, .paused:
            if screenLockHoldActive { return }
            // The microphone or the disk may be back.
            break
        case .idle, .standby:
            return
        }
        reconcile()
    }

    private func inputDevicesChanged() {
        deviceChangeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.restartForDeviceChange() }
        deviceChangeWork = work
        // CoreAudio reports several changes for one plug; wait for things to settle.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func restartForDeviceChange() {
        refreshInputDevices()
        let key = effectiveDeviceKey
        guard key != deviceKey else { return }
        if key.isEmpty {
            log(.deviceChanged, "输入设备被拔掉了：\(deviceName)")
        } else {
            let activeName = UInt32(key).map(AudioDevices.name(of:)) ?? AudioDevices.defaultInputName
            log(.deviceChanged, "输入设备：\(activeName)")
        }
        deviceKey = key
        nextAttemptAt = .distantPast
        requestRestart()
        reconcile()
    }

    private func engineConfigurationChanged() {
        // The engine also reports its configuration right after a start; leave that alone.
        guard Date() >= graceUntil - 15, Date().timeIntervalSince(lastRestartAt) >= 5 else { return }
        lastRestartAt = Date()
        log(.deviceChanged, "输入设备的格式变了，重新开始录音")
        nextAttemptAt = .distantPast
        requestRestart()
        reconcile()
    }

    private func wentToSleep() {
        guard !sleeping else { return }
        sleeping = true
        log(.sleep, recorder.isRecording ? "电脑要睡了，先结束当前这一块" : "")
        reconcile()
    }

    private func wokeUp() {
        sleeping = false
        nextAttemptAt = .distantPast
        log(.wake, wantsRecording ? "电脑醒了，继续录音" : "")
        reconcile()
    }

    // MARK: - Housekeeping

    private func updateFreshnessTimer() {
        if status == .recording {
            guard freshnessTimer == nil else { return }
            freshnessTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.checkLevelFreshness() }
            }
        } else {
            freshnessTimer?.invalidate()
            freshnessTimer = nil
        }
    }

    private func refreshCounters() {
        let today = DayTime.dayKey(for: Date())
        let store = store
        maintenanceQueue.async { [weak self] in
            let seconds = Double((try? store.coveredRecordedMS(onDay: today)) ?? 0) / 1000
            let count = (try? store.chunks(onDay: today).count) ?? 0
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.todaySeconds != seconds { self.todaySeconds = seconds }
                if self.chunkCount != count { self.chunkCount = count }
            }
        }
    }

    private func log(_ kind: EventKind, _ message: String = "") {
        let now = DayTime.nowMS()
        let store = store
        maintenanceQueue.async { [weak self] in
            try? store.addEvent(kind, message, at: now)
            let loaded = (try? store.events(limit: 100)) ?? []
            Task { @MainActor [weak self] in
                self?.eventLog.events = loaded
            }
        }
    }

    /// Writes down a problem, but the same one at most once a minute: retries repeat themselves.
    private func logProblem(_ message: String) {
        if lastErrorLogged == message, Date().timeIntervalSince(lastErrorLoggedAt) < 60 { return }
        lastErrorLogged = message
        lastErrorLoggedAt = Date()
        log(.error, message)
    }

    private func reloadEvents() {
        let store = store
        maintenanceQueue.async { [weak self] in
            let loaded = (try? store.events(limit: 100)) ?? []
            Task { @MainActor [weak self] in
                self?.eventLog.events = loaded
            }
        }
    }

    private static func makeProbing(_ verification: AppEnvironment.Overrides) -> VolumeProbing {
        guard let window = verification.unplug, let folder = verification.externalFolder else { return RealVolumeProbing() }
        return WindowedProbing(base: RealVolumeProbing(), hiding: folder, during: window)
    }

    private static func recoveryRoots(for location: StorageLocation) -> [URL] {
        var roots = [StorageLayout.defaultRecordingsDirectory, StorageLayout.stagingDirectory]
        if let external = location.resolve() { roots.append(external) }
        return roots
    }

    private static func recoverLeftovers(in roots: [URL]) -> Int {
        var count = 0
        for root in roots {
            let days = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
            for day in days {
                let isDirectory = (try? day.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                guard isDirectory else { continue }
                count += ChunkTranscoder.recover(in: day).compressed.count
            }
        }
        return count
    }
}

private final class AtomicFlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }

    func set(_ newValue: Bool) {
        lock.lock()
        defer { lock.unlock() }
        flag = newValue
    }
}
