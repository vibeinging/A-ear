import Accelerate
import AVFoundation
import AearCore
import Foundation
@preconcurrency import AVFAudio

/// Background-reliable single-session iPhone audio recorder using `AVAudioEngine` with
/// frame-count 5-minute `.m4a` rotation, real-time waveform metering, live 16 kHz PCM
/// streaming, and automatic recovery from phone-call / Siri / audio-route interruptions.
@MainActor
final class PhoneRecorder: NSObject, ObservableObject {
    enum State: Equatable {
        case idle
        case recording
        case interrupted
        case error(String)
    }

    static let chunkSeconds: TimeInterval = 300

    @Published private(set) var state: State = .idle
    @Published private(set) var startedAt: Date?
    @Published private(set) var elapsedSeconds: TimeInterval = 0
    @Published private(set) var currentLevel: Float = 0
    @Published private(set) var levelHistory: [Float] = Array(repeating: 0.08, count: 24)
    @Published private(set) var sealedChunkCount = 0
    @Published private(set) var errorMessage: String?

    var isRecording: Bool { state == .recording }
    var isActive: Bool { state == .recording || state == .interrupted }

    var onSessionStarted: ((Int64) -> Void)?
    var onSessionStopped: (() -> Void)?
    var onChunkStarted: ((Int64) -> Void)?
    var onChunkSealed: ((URL, Int64, Int64) -> Void)?
    var onLivePCM: (@Sendable (AVAudioPCMBuffer) -> Void)?

    private let writer = PhoneAACWriter(chunkSeconds: chunkSeconds)
    private let livePipeline = PhoneLivePipeline()
    private let meterGate = MeterThrottle(interval: 1.0 / 15.0)
    private var engine: AVAudioEngine?
    private var elapsedTimer: Timer?
    private var wantsRecording = false
    private var observers: [NSObjectProtocol] = []

    override init() {
        super.init()
        writer.onChunkStarted = { [weak self] startMS in
            Task { @MainActor [weak self] in
                self?.onChunkStarted?(startMS)
            }
        }
        writer.onChunkSealed = { [weak self] url, startMS, durMS in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.sealedChunkCount += 1
                self.onChunkSealed?(url, startMS, durMS)
            }
        }
        writer.onError = { [weak self] message in
            Task { @MainActor [weak self] in
                self?.stopForError(message)
            }
        }
        observeAudioNotifications()
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func toggle() {
        if isActive || wantsRecording {
            stop()
        } else {
            start()
        }
    }

    func start() {
        errorMessage = nil
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard granted else {
                    let msg = "请在 iPhone「设置 › A-ear」中允许使用麦克风"
                    self.errorMessage = msg
                    self.state = .error(msg)
                    return
                }
                self.beginSession(isResume: false)
            }
        }
    }

    func stop() {
        wantsRecording = false
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        teardownEngineAndSeal()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        state = .idle
        startedAt = nil
        elapsedSeconds = 0
        currentLevel = 0
        levelHistory = Array(repeating: 0.08, count: 24)
        onSessionStopped?()
    }

    // MARK: - Single-Session Engine

    private func beginSession(isResume: Bool) {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.defaultToSpeaker, .mixWithOthers]
            )
            try session.setActive(true)
        } catch {
            let msg = "无法激活录音会话：\(error.localizedDescription)"
            errorMessage = msg
            state = .error(msg)
            wantsRecording = false
            return
        }

        let eng = AVAudioEngine()
        let input = eng.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            let msg = "麦克风输入格式不可用"
            errorMessage = msg
            state = .error(msg)
            wantsRecording = false
            return
        }

        let initialChunkStartMS = writer.prepare(inputFormat: inputFormat)
        livePipeline.prepare(inputFormat: inputFormat)

        let writer = self.writer
        let livePipeline = self.livePipeline
        let meterGate = self.meterGate
        let onLivePCM = self.onLivePCM

        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            guard buffer.frameLength > 0 else { return }

            if meterGate.shouldEmit() {
                var rms: Float = 0
                if let samples = buffer.floatChannelData?[0] {
                    vDSP_rmsqv(samples, 1, &rms, vDSP_Length(buffer.frameLength))
                } else if let samples = buffer.int16ChannelData?[0] {
                    let count = Int(buffer.frameLength)
                    var sumSq: Float = 0
                    for i in 0..<count {
                        let s = Float(samples[i]) / 32768.0
                        sumSq += s * s
                    }
                    rms = count > 0 ? sqrtf(sumSq / Float(count)) : 0
                }
                let dBFS = 20 * log10(max(rms, 1e-6))
                let normalized = min(max((dBFS + 58) / 50, 0.06), 1.0)
                Task { @MainActor [weak self] in
                    self?.pushLevel(normalized)
                }
            }

            if let writerCopy = Self.copyBuffer(buffer) {
                writer.append(writerCopy)
            }
            if let onLivePCM, let liveCopy = Self.copyBuffer(buffer) {
                livePipeline.process(liveCopy, deliver: onLivePCM)
            }
        }

        do {
            eng.prepare()
            try eng.start()
        } catch {
            input.removeTap(onBus: 0)
            let msg = "无法开始录音：\(error.localizedDescription)"
            errorMessage = msg
            state = .error(msg)
            wantsRecording = false
            return
        }

        engine = eng
        wantsRecording = true
        errorMessage = nil
        if startedAt == nil {
            startedAt = Date()
            elapsedSeconds = 0
        }
        state = .recording
        startElapsedTimer()

        if !isResume {
            sealedChunkCount = 0
            onSessionStarted?(initialChunkStartMS)
        } else {
            onChunkStarted?(initialChunkStartMS)
        }
    }

    private func restartEngine(isResume: Bool) {
        guard wantsRecording else { return }
        teardownEngineAndSeal()
        beginSession(isResume: isResume)
    }

    private func teardownEngineAndSeal() {
        if let eng = engine {
            eng.inputNode.removeTap(onBus: 0)
            eng.stop()
            engine = nil
        }
        if let sealed = writer.finishCurrentChunk() {
            sealedChunkCount += 1
            onChunkSealed?(sealed.0, sealed.1, sealed.2)
        }
    }

    private func stopForError(_ message: String) {
        wantsRecording = false
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        teardownEngineAndSeal()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        errorMessage = message
        state = .error(message)
        currentLevel = 0
        levelHistory = Array(repeating: 0.08, count: 24)
        onSessionStopped?()
    }

    private func startElapsedTimer() {
        elapsedTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let startedAt = self.startedAt, self.isActive else { return }
                self.elapsedSeconds = max(0, Date().timeIntervalSince(startedAt))
            }
        }
        timer.tolerance = 0.1
        elapsedTimer = timer
    }

    private func pushLevel(_ normalized: Float) {
        guard state == .recording else { return }
        currentLevel = normalized
        var next = levelHistory
        if next.count >= 24 { next.removeFirst() }
        next.append(normalized)
        levelHistory = next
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

    // MARK: - Interruption & Route Recovery

    private func observeAudioNotifications() {
        let center = NotificationCenter.default
        let intObs = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let info = note.userInfo,
                  let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
            Task { @MainActor [weak self] in
                guard let self, self.wantsRecording else { return }
                switch type {
                case .began:
                    self.teardownEngineAndSeal()
                    self.state = .interrupted
                    self.currentLevel = 0
                case .ended:
                    self.beginSession(isResume: true)
                @unknown default:
                    break
                }
            }
        }

        let routeObs = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let info = note.userInfo,
                  let rawReason = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) else { return }
            guard reason == .newDeviceAvailable || reason == .oldDeviceUnavailable || reason == .override else {
                return
            }
            Task { @MainActor [weak self] in
                guard let self, self.wantsRecording, self.state == .recording else { return }
                self.restartEngine(isResume: true)
            }
        }

        let configObs = center.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let sender = note.object as? AVAudioEngine
            Task { @MainActor [weak self] in
                guard let self,
                      self.wantsRecording,
                      self.state == .recording,
                      sender == nil || sender === self.engine else { return }
                self.restartEngine(isResume: true)
            }
        }

        observers = [intObs, routeObs, configObs]
    }
}

private final class MeterThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private let interval: TimeInterval
    private var lastEmit: CFAbsoluteTime = 0

    init(interval: TimeInterval) {
        self.interval = interval
    }

    func shouldEmit() -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        defer { lock.unlock() }
        if now - lastEmit >= interval {
            lastEmit = now
            return true
        }
        return false
    }
}

private final class PhoneLivePipeline: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.four.aear.ios.live-convert", qos: .userInitiated)
    private var converter: AVAudioConverter?
    private var sourceFormat: AVAudioFormat?

    func prepare(inputFormat: AVAudioFormat) {
        queue.sync {
            self.sourceFormat = inputFormat
            self.converter = AVAudioConverter(from: inputFormat, to: IOSLiveTranscriber.pcm16kFormat)
        }
    }

    func process(_ buffer: AVAudioPCMBuffer, deliver: @escaping @Sendable (AVAudioPCMBuffer) -> Void) {
        queue.async { [weak self] in
            guard let self, let converter = self.converter, let srcFmt = self.sourceFormat else { return }
            let target = IOSLiveTranscriber.pcm16kFormat
            if srcFmt.sampleRate == target.sampleRate && srcFmt.channelCount == target.channelCount {
                deliver(buffer)
                return
            }
            let ratio = target.sampleRate / max(srcFmt.sampleRate, 1)
            let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
            guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: max(capacity, 1)) else { return }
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
            guard status != .error, out.frameLength > 0 else { return }
            deliver(out)
        }
    }
}

/// Serial, off-main-thread AAC `.m4a` writer rotating cleanly by incoming 16 kHz audio frame count.
private final class PhoneAACWriter: @unchecked Sendable {
    var onChunkStarted: ((Int64) -> Void)?
    var onChunkSealed: ((URL, Int64, Int64) -> Void)?
    var onError: ((String) -> Void)?

    private static let pcm16kFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )!

    private let queue = DispatchQueue(label: "com.four.aear.ios.writer", qos: .utility)
    private let chunkSeconds: TimeInterval

    private var file: AVAudioFile?
    private var fileURL: URL?
    private var chunkStartMS: Int64 = 0
    private var framesWritten: AVAudioFramePosition = 0
    private var sampleRate: Double = 16_000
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

    func prepare(inputFormat: AVAudioFormat) -> Int64 {
        queue.sync {
            self.inputFormat = inputFormat
            self.sampleRate = Self.pcm16kFormat.sampleRate
            self.converter = (inputFormat == Self.pcm16kFormat)
                ? nil
                : AVAudioConverter(from: inputFormat, to: Self.pcm16kFormat)
            self.openNextFileLocked()
            return self.chunkStartMS
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.file == nil {
                self.openNextFileLocked()
            }
            guard let file = self.file else { return }
            guard let pcm16k = self.convertTo16k(buffer) else { return }
            do {
                try file.write(from: pcm16k)
                self.framesWritten += AVAudioFramePosition(pcm16k.frameLength)
                let elapsedSec = Double(self.framesWritten) / Self.pcm16kFormat.sampleRate
                if elapsedSec >= self.chunkSeconds {
                    _ = self.sealCurrentFileLocked(emitCallback: true)
                    self.openNextFileLocked()
                    if self.file != nil {
                        self.onChunkStarted?(self.chunkStartMS)
                    }
                }
            } catch {
                self.onError?("写入录音失败：\(error.localizedDescription)")
            }
        }
    }

    func finishCurrentChunk() -> (URL, Int64, Int64)? {
        queue.sync {
            self.sealCurrentFileLocked(emitCallback: false)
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

    private func openNextFileLocked() {
        guard inputFormat != nil else { return }
        let nowMS = DayTime.nowMS()
        let folder = StorageLayout.dayDirectory(root: StorageLayout.defaultRecordingsDirectory, day: DayTime.dayKey(forMS: nowMS))
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let stem = DayTime.chunkFileStem(forMS: nowMS)
            var url = folder.appendingPathComponent("\(stem).m4a")
            var suffix = 1
            while FileManager.default.fileExists(atPath: url.path) {
                url = folder.appendingPathComponent("\(stem)-\(suffix).m4a")
                suffix += 1
            }
            file = try AVAudioFile(
                forWriting: url,
                settings: Self.aacSettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            fileURL = url
            chunkStartMS = nowMS
            framesWritten = 0
        } catch {
            file = nil
            fileURL = nil
            onError?("创建录音文件失败：\(error.localizedDescription)")
        }
    }

    @discardableResult
    private func sealCurrentFileLocked(emitCallback: Bool = true) -> (URL, Int64, Int64)? {
        guard let url = fileURL else { return nil }
        let startMS = chunkStartMS
        let audioMS = Int64((Double(framesWritten) / Self.pcm16kFormat.sampleRate * 1000.0).rounded())
        let wallMS = max(0, DayTime.nowMS() - startMS)
        let durationMS = audioMS > 0 ? audioMS : wallMS
        file = nil
        fileURL = nil
        framesWritten = 0

        guard durationMS >= 1_000, FileManager.default.fileExists(atPath: url.path) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        if emitCallback {
            onChunkSealed?(url, startMS, durationMS)
        }
        return (url, startMS, durationMS)
    }
}
