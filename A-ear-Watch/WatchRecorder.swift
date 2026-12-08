import AVFoundation
import AearCore
import Foundation
import WatchKit

/// Ultra-low-power continuous audio recorder for Apple Watch with seamless background rotation.
///
/// Power & background reliability design:
/// - Keeps a SINGLE `AVAudioSession(.record)` + `AVAudioEngine` input tap alive for the entire
///   session, never stopping/restarting the hardware recorder at chunk boundaries (which watchOS
///   can reject when the screen is off).
/// - Encodes directly to hardware AAC-LC 16 kHz mono 24 kbps (~10.8 MB/hr) via `AVAudioFile` on a
///   low-priority serial queue, with zero metering or on-watch DSP/transcription.
/// - Rotates every `chunkSeconds` (5 min) driven directly by incoming audio frame count so chunk
///   sealing continues reliably even when watchOS throttles `Timer` in wrist-down / screen-off mode.
/// - Automatically resumes after phone calls/Siri interruptions and stops cleanly below 10% battery.
@MainActor
final class WatchRecorder: NSObject, ObservableObject {
    enum State: Equatable {
        case idle
        case recording
        case interrupted
        case error(String)
    }

    /// 5 minutes per chunk: balances crash safety against minimizing file-rotation wakeups.
    static let chunkSeconds: TimeInterval = 300
    /// Auto-stop threshold to protect Watch battery for the rest of the day.
    static let lowBatteryCutoff: Float = 0.10

    @Published private(set) var state: State = .idle
    @Published private(set) var sessionStartedAt: Date?
    @Published private(set) var sealedChunkCount = 0
    @Published private(set) var bookmarkCount = 0
    @Published private(set) var batteryLevel: Float = 1.0
    @Published private(set) var lowBatteryStopped = false

    private let sync: WatchSyncManager
    private let writer: SeamlessAACWriter
    private var engine: AVAudioEngine?
    private var wantsRecording = false
    private var interruptionObserver: NSObjectProtocol?

    init(sync: WatchSyncManager) {
        self.sync = sync
        self.writer = SeamlessAACWriter(chunkSeconds: Self.chunkSeconds)
        super.init()
        WKInterfaceDevice.current().isBatteryMonitoringEnabled = true
        refreshBattery()
        observeInterruptions()

        writer.onChunkSealed = { [weak self] url, startMS, durationMS, bookmarks in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.sealedChunkCount += 1
                self.sync.enqueueChunk(fileURL: url, startMS: startMS, durationMS: durationMS, bookmarksMS: bookmarks)
                self.checkBatteryAfterRotation()
            }
        }
        writer.onError = { [weak self] message in
            Task { @MainActor [weak self] in
                self?.stopForError(message)
            }
        }

        sync.enqueuePendingLocalFiles()
        sync.pushWatchStatus(isRecording: false, batteryLevel: batteryLevel)
    }

    deinit {
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
    }

    func toggle() {
        if wantsRecording {
            stop()
        } else {
            start()
        }
    }

    func start() {
        refreshBattery()
        lowBatteryStopped = false
        if batteryLevel >= 0, batteryLevel <= Self.lowBatteryCutoff {
            lowBatteryStopped = true
            state = .error("电量低于 10%，已暂停录音以省电")
            return
        }

        AVAudioApplication.requestRecordPermission { [weak self] granted in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard granted else {
                    self.state = .error("请在手表设置中允许 A-ear 使用麦克风")
                    return
                }
                self.beginSession()
            }
        }
    }

    func stop() {
        wantsRecording = false
        teardownEngineAndSeal()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        sessionStartedAt = nil
        state = .idle
        refreshBattery()
        WKInterfaceDevice.current().play(.stop)
        sync.pushWatchStatus(isRecording: false, batteryLevel: batteryLevel)
    }

    /// Drops a wall-clock bookmark inside the current chunk so the user can jump back later.
    func addBookmark() {
        guard state == .recording else { return }
        writer.addBookmark(DayTime.nowMS())
        bookmarkCount += 1
        WKInterfaceDevice.current().play(.click)
    }

    // MARK: - Single-Session Seamless Engine

    private func beginSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: [])
            try session.setActive(true)
        } catch {
            state = .error("无法激活录音会话：\(error.localizedDescription)")
            return
        }

        let eng = AVAudioEngine()
        let input = eng.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            state = .error("麦克风输入格式不可用")
            return
        }

        let writer = self.writer
        writer.prepare(inputFormat: inputFormat)

        // Large 4096-frame tap reduces CPU wakeups for all-day battery life.
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { buffer, _ in
            writer.append(buffer)
        }

        do {
            eng.prepare()
            try eng.start()
        } catch {
            input.removeTap(onBus: 0)
            state = .error("无法启动录音引擎：\(error.localizedDescription)")
            return
        }

        engine = eng
        wantsRecording = true
        if sessionStartedAt == nil { sessionStartedAt = Date() }
        state = .recording
        WKInterfaceDevice.current().play(.start)
        sync.pushWatchStatus(isRecording: true, batteryLevel: batteryLevel)
    }

    private func teardownEngineAndSeal() {
        if let eng = engine {
            eng.inputNode.removeTap(onBus: 0)
            eng.stop()
            engine = nil
        }
        writer.finishCurrentChunk()
    }

    private func checkBatteryAfterRotation() {
        guard wantsRecording, state == .recording else { return }
        refreshBattery()
        if batteryLevel >= 0, batteryLevel <= Self.lowBatteryCutoff {
            lowBatteryStopped = true
            stop()
            state = .error("电量低于 10%，已自动保存并停录")
        } else {
            sync.pushWatchStatus(isRecording: true, batteryLevel: batteryLevel)
        }
    }

    private func stopForError(_ message: String) {
        wantsRecording = false
        teardownEngineAndSeal()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        state = .error(message)
        sync.pushWatchStatus(isRecording: false, batteryLevel: batteryLevel)
    }

    private func refreshBattery() {
        let level = WKInterfaceDevice.current().batteryLevel
        if level >= 0 { batteryLevel = level }
    }

    // MARK: - Interruption Recovery (Phone calls, Siri, Alarms)

    private func observeInterruptions() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let info = notification.userInfo,
                  let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
            Task { @MainActor [weak self] in
                guard let self, self.wantsRecording else { return }
                switch type {
                case .began:
                    self.teardownEngineAndSeal()
                    self.state = .interrupted
                case .ended:
                    self.beginSession()
                @unknown default:
                    break
                }
            }
        }
    }
}

/// Serial, off-main-thread AAC `.m4a` writer that rotates files seamlessly by 16 kHz frame count
/// without interrupting `AVAudioSession` or `AVAudioEngine`.
private final class SeamlessAACWriter: @unchecked Sendable {
    var onChunkSealed: ((URL, Int64, Int64, [Int64]) -> Void)?
    var onError: ((String) -> Void)?

    private static let pcm16kFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )!

    private let queue = DispatchQueue(label: "com.four.aear.watch.writer", qos: .utility)
    private let chunkSeconds: TimeInterval

    private var file: AVAudioFile?
    private var fileURL: URL?
    private var chunkStartMS: Int64 = 0
    private var framesWritten: AVAudioFramePosition = 0
    private var sampleRate: Double = 16_000
    private var bookmarksMS: [Int64] = []
    private var inputFormat: AVAudioFormat?
    private var converter: AVAudioConverter?

    private static let aacSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: 16_000,
        AVNumberOfChannelsKey: 1,
        AVEncoderBitRateKey: 24_000,
        AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
    ]

    init(chunkSeconds: TimeInterval) {
        self.chunkSeconds = chunkSeconds
    }

    func prepare(inputFormat: AVAudioFormat) {
        queue.sync {
            self.inputFormat = inputFormat
            self.sampleRate = Self.pcm16kFormat.sampleRate
            self.converter = (inputFormat == Self.pcm16kFormat)
                ? nil
                : AVAudioConverter(from: inputFormat, to: Self.pcm16kFormat)
            self.openNextFileLocked()
        }
    }

    func addBookmark(_ ms: Int64) {
        queue.async { [weak self] in
            self?.bookmarksMS.append(ms)
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        // Copy PCM buffer because AVAudioEngine reuses the underlying memory after tap returns.
        guard let copy = Self.copyBuffer(buffer) else { return }

        queue.async { [weak self] in
            guard let self else { return }
            if self.file == nil { self.openNextFileLocked() }
            guard let file = self.file else { return }
            guard let pcm16k = self.convertTo16k(copy) else { return }
            do {
                try file.write(from: pcm16k)
                self.framesWritten += AVAudioFramePosition(pcm16k.frameLength)
                let elapsedSec = Double(self.framesWritten) / Self.pcm16kFormat.sampleRate
                if elapsedSec >= self.chunkSeconds {
                    self.sealCurrentFileLocked()
                    self.openNextFileLocked()
                }
            } catch {
                self.onError?("写入录音失败：\(error.localizedDescription)")
            }
        }
    }

    func finishCurrentChunk() {
        queue.sync {
            self.sealCurrentFileLocked()
        }
    }

    private func convertTo16k(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let converter else { return buffer }
        let ratio = Self.pcm16kFormat.sampleRate / max(buffer.format.sampleRate, 1)
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: Self.pcm16kFormat, frameCapacity: max(capacity, 1)) else {
            return nil
        }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, out.frameLength > 0 else { return nil }
        return out
    }

    private static func copyBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else {
            return nil
        }
        copy.frameLength = buffer.frameLength
        let srcList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffer.audioBufferList))
        let dstList = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        let count = min(srcList.count, dstList.count)
        for i in 0..<count {
            guard let srcData = srcList[i].mData, let dstData = dstList[i].mData else { continue }
            let bytes = min(Int(srcList[i].mDataByteSize), Int(dstList[i].mDataByteSize))
            if bytes > 0 {
                memcpy(dstData, srcData, bytes)
                dstList[i].mDataByteSize = UInt32(bytes)
            }
        }
        return copy
    }

    private func openNextFileLocked() {
        guard inputFormat != nil else { return }
        let nowMS = DayTime.nowMS()
        let folder = WatchSyncManager.pendingDirectory
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let stem = DayTime.chunkFileStem(forMS: nowMS)
            let day = DayTime.dayKey(forMS: nowMS)
            let url = folder.appendingPathComponent("\(day)_\(stem)_\(UUID().uuidString.prefix(4)).m4a")
            file = try AVAudioFile(
                forWriting: url,
                settings: Self.aacSettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            fileURL = url
            chunkStartMS = nowMS
            framesWritten = 0
            bookmarksMS = []
        } catch {
            file = nil
            fileURL = nil
            onError?("创建录音文件失败：\(error.localizedDescription)")
        }
    }

    private func sealCurrentFileLocked() {
        guard let url = fileURL else { return }
        let startMS = chunkStartMS
        let bookmarks = bookmarksMS
        let audioMS = Int64((Double(framesWritten) / Self.pcm16kFormat.sampleRate * 1000.0).rounded())
        let wallMS = max(0, DayTime.nowMS() - startMS)
        let durationMS = audioMS > 0 ? audioMS : wallMS
        // Releasing AVAudioFile flushes & finalizes the .m4a moov atom.
        file = nil
        fileURL = nil
        framesWritten = 0
        bookmarksMS = []

        guard durationMS >= 1_000, FileManager.default.fileExists(atPath: url.path) else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        onChunkSealed?(url, startMS, durationMS, bookmarks)
    }
}
