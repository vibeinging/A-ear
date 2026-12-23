import Accelerate
import AVFoundation
import CoreAudio
import AearCore
@preconcurrency import AVFAudio

public enum AudioRecorderError: Error, LocalizedError {
    case noInputDevice
    case alreadyRunning
    case cannotStart(String)

    public var errorDescription: String? {
        switch self {
        case .noInputDevice: return "没有可用的输入设备"
        case .alreadyRunning: return "录音已经在进行"
        case .cannotStart(let reason): return "无法开始录音：\(reason)"
        }
    }
}

/// One finished recording file. `startMS` is the wall-clock instant of its first frame.
public struct SealedChunk: Sendable, Codable, Equatable {
    public var fileURL: URL
    public var day: String
    public var startMS: Int64
    public var durationMS: Int64
    public var byteCount: Int64
    public var deviceName: String
    /// Audio the writer queue could not keep up with inside this chunk.
    public var droppedFrames: Int64
}

public enum RecorderEvent: Sendable {
    case started(device: String, sampleRate: Double, channels: UInt32)
    case chunkSealed(SealedChunk)
    case backlogDropped(frames: Int64)
    case error(String)
    case stopped
}

/// Captures audio from a source (by default the system's default input device) and writes AAC chunks.
///
/// The capture callback only copies buffers into a queue; conversion and disk writes happen on a
/// private serial queue, so a slow or sleeping volume never stalls the audio thread.
public final class AudioRecorder: @unchecked Sendable {

    public struct Options: Sendable {
        /// Directory chunk files are written to. Change it between chunks to switch volumes.
        public var outputDirectory: URL
        public var chunkSeconds: Double
        /// Audio waiting to be written beyond this is dropped (and reported) instead of piling up.
        public var maxBacklogSeconds: Double
        /// A chunk that reached `chunkSeconds` waits up to this long for a pause before it is
        /// cut, so a sentence is not split across two files (and two recogniser runs).
        public var pauseGraceSeconds: Double
        /// How long it must have been quiet for a cut to land in the pause.
        public var pauseSeconds: Double

        public init(
            outputDirectory: URL, chunkSeconds: Double = 300, maxBacklogSeconds: Double = 60,
            pauseGraceSeconds: Double = 20, pauseSeconds: Double = 0.25
        ) {
            self.outputDirectory = outputDirectory
            self.chunkSeconds = chunkSeconds
            self.maxBacklogSeconds = maxBacklogSeconds
            self.pauseGraceSeconds = pauseGraceSeconds
            self.pauseSeconds = pauseSeconds
        }
    }

    private struct PendingBuffer {
        let buffer: AVAudioPCMBuffer
        /// Wall-clock instant of the buffer's first frame, taken on the audio thread.
        let startMS: Int64
    }

    private let writerQueue = DispatchQueue(label: "com.four.aear.chunk-writer", qos: .utility)
    /// Compresses closed chunks off the writer queue, so sealing never delays the next write.
    private let finalizeQueue = DispatchQueue(label: "com.four.aear.chunk-finalize", qos: .utility)
    private let lock = NSLock()

    // Guarded by `lock`: shared between the capture callback and the thread calling `stop()`.
    private var source: CaptureSource?
    private var pending: [PendingBuffer] = []
    private var draining = false
    private var backlogFrames: Int64 = 0
    private var unassignedDroppedFrames: Int64 = 0
    private var spares: [AVAudioPCMBuffer] = []
    private var lastDropReport: Date?
    private var lastCaptureMS: Int64 = 0
    private var running = false
    private var directory: URL
    private static let machSecondsPerTick: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        guard info.denom > 0 else { return 1e-9 }
        return Double(info.numer) / Double(info.denom) / 1_000_000_000
    }()
    private static let levelIntervalTicks: UInt64 = UInt64(0.125 / machSecondsPerTick)

    private var lastLevelHostTime: UInt64 = 0

    private let backlogLimitFrames: Int64

    // Writer queue only.
    private var writer: ChunkWriter?
    private var converter: AVAudioConverter?
    private var scratch: AVAudioPCMBuffer?
    private var sysScratch: [Float] = []
    private var liveMixScratch: AVAudioPCMBuffer?
    private var stereoScratch: AVAudioPCMBuffer?
    private var accepting = false
    private var chunkStartMS: Int64 = 0
    private var chunkFramesWritten: Int64 = 0
    private var chunkDroppedFrames: Int64 = 0
    private var deviceName = ""
    private var _activeMeetingLabel: String?
    private var _isMicrophoneMuted = false
    private var chunkMeetingLabel: String?
    private var cutPolicy: ChunkCutPolicy

    /// Reported on a recorder queue or on the thread calling `start()` / `stop()`.
    public var onEvent: (@Sendable (RecorderEvent) -> Void)?
    /// RMS level in dBFS, several times a second, on the audio thread.
    public var onLevel: (@Sendable (Float) -> Void)?
    /// Latest system audio peak (0...1) and whether non-zero samples have arrived, emitted at <= 8 Hz.
    public var onSystemLevel: (@Sendable (_ peak: Float, _ hasSignal: Bool) -> Void)?
    /// Converted 16 kHz mono Float32 PCM buffer, delivered on the writer queue for live ASR.
    /// The buffer is reused after the callback returns; consumers must copy before returning.
    public var onLivePCM: (@Sendable (AVAudioPCMBuffer) -> Void)?
    /// Wall-clock startMS whenever a new chunk file begins on the writer queue.
    public var onChunkStarted: (@Sendable (Int64) -> Void)?
    /// Optional system audio stream mixed into the 16 kHz mono PCM before writing and live ASR.
    public let systemAudioMixer = SystemAudioMixer()

    public init(options: Options) {
        directory = options.outputDirectory
        let rate = AudioSettings.sampleRate
        cutPolicy = ChunkCutPolicy(
            targetFrames: Int64(max(1, options.chunkSeconds) * rate),
            // Short chunks (tests, verification runs) wait proportionally less.
            graceFrames: Int64(max(0, min(options.pauseGraceSeconds, options.chunkSeconds / 10)) * rate),
            quietFrames: Int64(max(0.05, options.pauseSeconds) * rate),
            sampleRate: rate
        )
        backlogLimitFrames = Int64(max(1, options.maxBacklogSeconds) * AudioSettings.sampleRate)
    }

    public convenience init() {
        self.init(options: Options(outputDirectory: StorageLayout.defaultRecordingsDirectory))
    }

    public var isRecording: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    /// Active local call/meeting label (e.g. "腾讯会议", "飞书会议") so ambient chunks seal cleanly
    /// at meeting boundaries and mono-fallback meeting chunks preserve their meeting identity.
    public var activeMeetingLabel: String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _activeMeetingLabel
        }
        set {
            lock.lock()
            _activeMeetingLabel = newValue
            lock.unlock()
        }
    }

    /// When true while dual-track system audio is active, zeroes out the microphone channel
    /// ("左轨 · 我") so room noise is excluded while computer audio ("右轨 · 对方") keeps recording.
    public var isMicrophoneMuted: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _isMicrophoneMuted
        }
        set {
            lock.lock()
            _isMicrophoneMuted = newValue
            lock.unlock()
        }
    }

    /// Directory for chunks that start from now on. Ignored while `chunkDirectory` is set.
    public var outputDirectory: URL {
        get {
            lock.lock()
            defer { lock.unlock() }
            return directory
        }
        set {
            lock.lock()
            directory = newValue
            lock.unlock()
        }
    }

    /// Asked on the writer queue, right before a chunk is created, where it should go.
    /// nil keeps the recorder from writing: audio is dropped until a directory comes back,
    /// which is what storage does when it needs recording to stop.
    public var chunkDirectory: (@Sendable (Int64) -> URL?)?

    /// Whether buffers arrived within the last few seconds. A recorder that is running but
    /// not receiving audio has lost its device.
    public var isReceivingAudio: Bool {
        lock.lock()
        defer { lock.unlock() }
        guard running, lastCaptureMS > 0 else { return false }
        return DayTime.nowMS() - lastCaptureMS < 5_000
    }

    /// Starts capture. `source` defaults to the system's default input device.
    public func start(using source: CaptureSource = EngineCaptureSource()) throws {
        lock.lock()
        if running {
            lock.unlock()
            throw AudioRecorderError.alreadyRunning
        }
        running = true
        lastLevelHostTime = 0
        self.source = source
        lock.unlock()

        let format = source.format
        guard format.channelCount > 0, format.sampleRate > 0 else {
            markStopped()
            throw AudioRecorderError.noInputDevice
        }
        guard let converter = AVAudioConverter(from: format, to: AudioSettings.pcmFormat) else {
            markStopped()
            throw AudioRecorderError.cannotStart("无法把 \(format.sampleRate) Hz \(format.channelCount) 声道转成录音格式")
        }

        deviceName = source.deviceName
        writerQueue.sync {
            self.converter = converter
            writer = nil
            accepting = true
            chunkFramesWritten = 0
            chunkDroppedFrames = 0
        }

        do {
            try source.start { [weak self] buffer, time in
                self?.capture(buffer, at: time)
            }
        } catch {
            writerQueue.sync { accepting = false }
            markStopped()
            throw error
        }
        onEvent?(.started(device: deviceName, sampleRate: format.sampleRate, channels: format.channelCount))
    }

    /// Stops capture, writes out everything queued and seals the last chunk.
    /// Set `waitForCompression` to `false` when callers (e.g. interactive mode switches) want
    /// immediate return after sealing while AAC compression finishes on `finalizeQueue`.
    public func stop(waitForCompression: Bool = true) {
        lock.lock()
        let wasRunning = running
        let activeSource = source
        running = false
        lock.unlock()
        guard wasRunning else { return }

        activeSource?.stop()
        writerQueue.sync {
            drain()
            accepting = false
            if let writer, let converter {
                flush(into: writer, converter: converter)
            }
            sealChunk()
        }
        // Everything that was captured is compressed and reported once this returns when requested.
        if waitForCompression {
            finalizeQueue.sync {}
        }
        onEvent?(.stopped)
    }

    // MARK: - Audio thread

    private func capture(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime) {
        guard buffer.frameLength > 0, let copy = copyForQueue(buffer) else { return }
        reportLevel(buffer)
        let startMS = wallTimeMS(for: time)

        lock.lock()
        lastCaptureMS = DayTime.nowMS()
        if backlogFrames + Int64(copy.frameLength) >= backlogLimitFrames {
            unassignedDroppedFrames += Int64(copy.frameLength)
            let shouldReport = lastDropReport.map { Date().timeIntervalSince($0) >= 1 } ?? true
            if shouldReport { lastDropReport = Date() }
            let dropped = unassignedDroppedFrames
            lock.unlock()
            release(copy)
            if shouldReport { onEvent?(.backlogDropped(frames: dropped)) }
            return
        }
        pending.append(PendingBuffer(buffer: copy, startMS: startMS))
        backlogFrames += Int64(copy.frameLength)
        let mustDrain = !draining
        draining = true
        lock.unlock()
        if mustDrain {
            writerQueue.async { self.drain() }
        }
    }

    private func wallTimeMS(for time: AVAudioTime) -> Int64 {
        let now = Date()
        guard time.hostTime != 0 else { return Int64(now.timeIntervalSince1970 * 1000) }
        let elapsed = Double(mach_absolute_time() &- time.hostTime) * Self.machSecondsPerTick
        return Int64((now.timeIntervalSince1970 - elapsed) * 1000)
    }

    /// Works for Int16/Int32 devices as well as Float32 ones; the meter used to stay at zero
    /// for integer input, which looked exactly like a microphone that hears nothing.
    private func reportLevel(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0, (onLevel != nil || onSystemLevel != nil) else { return }
        let now = mach_absolute_time()
        if lastLevelHostTime != 0, now &- lastLevelHostTime < Self.levelIntervalTicks { return }
        lastLevelHostTime = now
        let micMutedInDualTrack = isMicrophoneMuted && systemAudioMixer.isActive
        if let onLevel {
            if micMutedInDualTrack {
                onLevel(-100)
            } else if let level = PCM.levelDB(of: buffer) {
                onLevel(max(level, -100))
            }
        }
        if let onSystemLevel, systemAudioMixer.isActive {
            let sample = systemAudioMixer.consumeRecentPeak()
            onSystemLevel(sample.peak, sample.hasNonZero)
        }
    }

    private func copyForQueue(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        lock.lock()
        if let last = spares.last, last.format == buffer.format, last.frameCapacity >= buffer.frameLength {
            spares.removeLast()
            lock.unlock()
            fill(last, from: buffer)
            return last
        }
        lock.unlock()
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: max(buffer.frameLength, 1)) else {
            return nil
        }
        fill(copy, from: buffer)
        return copy
    }

    /// Copies raw sample data whatever the PCM format. Works for Int16 input as well as Float32.
    private func fill(_ copy: AVAudioPCMBuffer, from buffer: AVAudioPCMBuffer) {
        // AudioBufferList starts with a count; the buffers themselves follow it.
        let buffers = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers)!
        let source = UnsafeRawPointer(buffer.audioBufferList).advanced(by: buffers).assumingMemoryBound(to: AudioBuffer.self)
        let target = UnsafeMutableRawPointer(copy.mutableAudioBufferList).advanced(by: buffers).assumingMemoryBound(to: AudioBuffer.self)
        let count = Int(min(buffer.audioBufferList.pointee.mNumberBuffers, copy.audioBufferList.pointee.mNumberBuffers))
        for index in 0..<count {
            let bytes = Int(source[index].mDataByteSize)
            guard bytes > 0, let from = source[index].mData, let to = target[index].mData else { continue }
            target[index].mDataByteSize = source[index].mDataByteSize
            to.copyMemory(from: from, byteCount: bytes)
        }
        copy.frameLength = buffer.frameLength
    }

    private func release(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        if spares.count < 8 { spares.append(buffer) }
        lock.unlock()
    }

    // MARK: - Writer queue

    private func drain() {
        while true {
            lock.lock()
            if pending.isEmpty {
                draining = false
                lock.unlock()
                return
            }
            let batch = pending
            pending.removeAll(keepingCapacity: true)
            lock.unlock()

            for item in batch {
                write(item)
                lock.lock()
                backlogFrames -= Int64(item.buffer.frameLength)
                lock.unlock()
                release(item.buffer)
            }
        }
    }

    private func write(_ item: PendingBuffer) {
        guard accepting, let converter else { return }
        let mic = converted(item.buffer, converter: converter)
        let count = Int(mic.frameLength)
        guard count > 0 else { return }

        if sysScratch.count < count { sysScratch = [Float](repeating: 0, count: count) }
        let sysActive = sysScratch.withUnsafeMutableBufferPointer { buf in
            systemAudioMixer.pop(into: buf.baseAddress!, frames: count)
        }
        if sysActive && isMicrophoneMuted, let micPtr = mic.floatChannelData?[0] {
            memset(micPtr, 0, count * MemoryLayout<Float>.stride)
        }

        // Mixed mono view (mic + system) feeds real-time live captions & pause-aware cut detection.
        let monoView: AVAudioPCMBuffer
        if sysActive, let mixed = makeMixedMono(mic: mic, sys: sysScratch, count: count) {
            monoView = mixed
        } else {
            monoView = mic
        }
        onLivePCM?(monoView)

        let desiredChannels: AVAudioChannelCount = sysActive ? 2 : 1
        let currentMeeting = activeMeetingLabel
        if let currentWriter = writer {
            let channelsChanged = currentWriter.channels != desiredChannels
            let meetingBoundaryCrossed = (chunkMeetingLabel != nil) != (currentMeeting != nil)
                && currentWriter.channels == 1 && desiredChannels == 1
            if channelsChanged || meetingBoundaryCrossed {
                sealChunk()
            } else if chunkMeetingLabel == nil, let currentMeeting {
                chunkMeetingLabel = currentMeeting
            }
        }

        if writer == nil {
            // With no directory to write to, the audio is dropped until storage asks to stop.
            guard let folder = folderForChunk(at: item.startMS) else {
                _ = cutPoint(in: monoView, framesWritten: 0, allowCut: false)
                return
            }
            beginChunk(at: item.startMS, in: folder, channels: desiredChannels)
        }

        // Build the buffer matching the open writer's channel layout (2-ch dual-track or 1-ch mono).
        let toWrite: AVAudioPCMBuffer
        if writer?.channels == 2, let stereo = makeStereo(mic: mic, sys: sysScratch, count: count) {
            toWrite = stereo
        } else {
            toWrite = monoView
        }

        // A chunk that is long enough ends inside this buffer once the room has been quiet for
        // a moment (or the grace period is over), at 20 ms precision rather than at a buffer
        // boundary: capture buffers are 85–260 ms, as long as the pause being looked for.
        guard let split = cutPoint(in: monoView, framesWritten: chunkFramesWritten, allowCut: true) else {
            append(toWrite)
            return
        }
        if split > 0, let head = slice(toWrite, from: 0, to: split) { append(head) }
        sealChunk()
        let startMS = item.startMS + Int64(split) * 1000 / Int64(AudioSettings.sampleRate)
        guard let folder = folderForChunk(at: startMS) else { return }
        beginChunk(at: startMS, in: folder, channels: desiredChannels)
        if split < count {
            let tailSource: AVAudioPCMBuffer
            if writer?.channels == 2, let stereo = makeStereo(mic: mic, sys: sysScratch, count: count) {
                tailSource = stereo
            } else {
                tailSource = monoView
            }
            if let tail = slice(tailSource, from: split, to: count) { append(tail) }
        }
    }

    private func append(_ buffer: AVAudioPCMBuffer) {
        guard let writer else { return }
        do {
            try writer.write(buffer)
            chunkFramesWritten += Int64(buffer.frameLength)
        } catch {
            fail(error)
        }
    }

    /// Feeds the cut policy in 20 ms steps and returns the frame the chunk should end at, if
    /// it should end inside this buffer.
    private func cutPoint(in output: AVAudioPCMBuffer, framesWritten: Int64, allowCut: Bool) -> Int? {
        guard let samples = output.floatChannelData?[0] else { return nil }
        let count = Int(output.frameLength)
        let window = Int(AudioSettings.sampleRate / 50)
        var cut: Int?
        var start = 0
        while start < count {
            let length = min(window, count - start)
            var meanSquare: Float = 0
            vDSP_measqv(samples + start, 1, &meanSquare, vDSP_Length(length))
            cutPolicy.observe(levelDB: 10 * log10(max(meanSquare, 1e-12)), frames: Int64(length))
            start += length
            if allowCut, cut == nil, cutPolicy.shouldCut(framesWritten: framesWritten + Int64(start)) {
                cut = start
            }
        }
        return cut
    }

    /// A copy of frames `from..<to` of a mono or stereo Float32 non-interleaved buffer.
    private func slice(_ buffer: AVAudioPCMBuffer, from: Int, to: Int) -> AVAudioPCMBuffer? {
        let length = to - from
        let channels = Int(buffer.format.channelCount)
        guard length > 0, let srcData = buffer.floatChannelData,
              let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: AVAudioFrameCount(length)),
              let dstData = copy.floatChannelData else { return nil }
        for ch in 0..<channels {
            dstData[ch].update(from: srcData[ch] + from, count: length)
        }
        copy.frameLength = AVAudioFrameCount(length)
        return copy
    }

    private func makeMixedMono(mic: AVAudioPCMBuffer, sys: [Float], count: Int) -> AVAudioPCMBuffer? {
        guard let micPtr = mic.floatChannelData?[0] else { return nil }
        let capacity = AVAudioFrameCount(count)
        let buf: AVAudioPCMBuffer
        if let existing = liveMixScratch, existing.frameCapacity >= capacity {
            buf = existing
        } else if let fresh = AVAudioPCMBuffer(pcmFormat: AudioSettings.pcmFormat, frameCapacity: capacity + 32) {
            liveMixScratch = fresh
            buf = fresh
        } else {
            return nil
        }
        guard let dst = buf.floatChannelData?[0] else { return nil }
        for i in 0..<count {
            let sum = micPtr[i] + sys[i]
            dst[i] = abs(sum) > 0.85 ? tanh(sum) : sum
        }
        buf.frameLength = capacity
        return buf
    }

    /// Packs local mic into Left (ch 0) and system audio into Right (ch 1) for dual-track meetings.
    private func makeStereo(mic: AVAudioPCMBuffer, sys: [Float], count: Int) -> AVAudioPCMBuffer? {
        guard let micPtr = mic.floatChannelData?[0] else { return nil }
        let capacity = AVAudioFrameCount(count)
        let buf: AVAudioPCMBuffer
        if let existing = stereoScratch, existing.frameCapacity >= capacity {
            buf = existing
        } else if let fresh = AVAudioPCMBuffer(pcmFormat: AudioSettings.stereoPCMFormat, frameCapacity: capacity + 32) {
            stereoScratch = fresh
            buf = fresh
        } else {
            return nil
        }
        guard let channels = buf.floatChannelData else { return nil }
        channels[0].update(from: micPtr, count: count)
        sys.withUnsafeBufferPointer { sysBuf in
            if let base = sysBuf.baseAddress {
                channels[1].update(from: base, count: count)
            }
        }
        buf.frameLength = capacity
        return buf
    }

    private func converted(_ input: AVAudioPCMBuffer, converter: AVAudioConverter) -> AVAudioPCMBuffer {
        var output: AVAudioPCMBuffer
        let ratio = AudioSettings.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount((Double(input.frameLength) * ratio).rounded(.up)) + 32
        if let scratch, scratch.frameCapacity >= capacity {
            output = scratch
        } else {
            output = AVAudioPCMBuffer(pcmFormat: AudioSettings.pcmFormat, frameCapacity: capacity)
                ?? AVAudioPCMBuffer(pcmFormat: AudioSettings.pcmFormat, frameCapacity: 0)!
            scratch = output
        }
        output.frameLength = 0
        var error: NSError?
        var consumed = false
        let status = converter.convert(to: output, error: &error, withInputFrom: { _, outStatus in
            // Handing the same buffer over twice would duplicate its start at every call.
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return input
        })
        if status == .error { fail(error ?? NSError(domain: "AearAudio", code: 1)) }
        return output
    }

    private func flush(into writer: ChunkWriter, converter: AVAudioConverter) {
        guard let output = scratch else { return }
        var finished = false
        while !finished {
            output.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: output, error: &error, withInputFrom: { _, outStatus in
                outStatus.pointee = .endOfStream
                return nil
            })
            if output.frameLength > 0 {
                do {
                    if writer.channels == 2 {
                        let zeros = [Float](repeating: 0, count: Int(output.frameLength))
                        if let stereo = makeStereo(mic: output, sys: zeros, count: Int(output.frameLength)) {
                            try writer.write(stereo)
                        }
                    } else {
                        try writer.write(output)
                    }
                    chunkFramesWritten += Int64(output.frameLength)
                } catch {
                    fail(error)
                    return
                }
            }
            if status == .error { fail(error ?? NSError(domain: "AearAudio", code: 1)) }
            finished = status != .haveData || output.frameLength == 0
        }
    }

    private func folderForChunk(at startMS: Int64) -> URL? {
        if let chunkDirectory { return chunkDirectory(startMS) }
        return outputDirectory
    }

    private func beginChunk(at startMS: Int64, in folder: URL, channels: AVAudioChannelCount) {
        let stamp = DayTime.chunkFileStem(forMS: startMS)
        var stem = stamp
        var suffix = 1
        // Neither the live file nor its compressed twin may exist yet: a compressed name that
        // is taken would be overwritten when the chunk is compressed.
        while FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(stem).\(AudioSettings.liveFileExtension)").path)
            || FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(stem).\(AudioSettings.fileExtension)").path) {
            stem = "\(stamp)-\(suffix)"
            suffix += 1
        }
        do {
            writer = try ChunkWriter(
                url: folder.appendingPathComponent("\(stem).\(AudioSettings.liveFileExtension)"),
                channels: channels
            )
            chunkStartMS = startMS
            chunkMeetingLabel = activeMeetingLabel
            chunkFramesWritten = 0
            lock.lock()
            chunkDroppedFrames = unassignedDroppedFrames
            unassignedDroppedFrames = 0
            lock.unlock()
            onChunkStarted?(startMS)
        } catch {
            fail(error)
        }
    }

    /// Closes the live PCM file and hands it to the finalize queue for compression.
    private func sealChunk() {
        guard let closed = writer else { return }
        writer = nil
        let meetingLabel = chunkMeetingLabel
        chunkMeetingLabel = nil
        let liveBytes = closed.close()
        guard chunkFramesWritten > 0 else {
            try? FileManager.default.removeItem(at: closed.url)
            return
        }
        let recordedDeviceName: String
        if closed.channels == 2, !deviceName.contains("系统") {
            recordedDeviceName = deviceName.isEmpty ? "麦克风 + 系统音频" : "\(deviceName) + 系统音频"
        } else if let meetingLabel, !meetingLabel.isEmpty,
                  !deviceName.contains("系统"), !deviceName.contains(" · ") {
            recordedDeviceName = deviceName.isEmpty ? "麦克风 · \(meetingLabel)" : "\(deviceName) · \(meetingLabel)"
        } else {
            recordedDeviceName = deviceName
        }
        let chunk = SealedChunk(
            fileURL: closed.url,
            day: DayTime.dayKey(forMS: chunkStartMS),
            startMS: chunkStartMS,
            durationMS: chunkFramesWritten * 1000 / Int64(AudioSettings.sampleRate),
            byteCount: liveBytes,
            deviceName: recordedDeviceName,
            droppedFrames: chunkDroppedFrames
        )
        finalizeQueue.async { [weak self] in
            self?.compress(chunk)
        }
    }

    /// Runs on the finalize queue. The live file is only removed once its compressed twin exists.
    private func compress(_ chunk: SealedChunk) {
        do {
            let target = try ChunkTranscoder.compress(liveURL: chunk.fileURL)
            try FileManager.default.removeItem(at: chunk.fileURL)
            var sealed = chunk
            sealed.fileURL = target
            sealed.byteCount = ChunkWriter.size(of: target)
            onEvent?(.chunkSealed(sealed))
        } catch {
            // The live PCM stays on disk; `ChunkTranscoder.recover` picks it up on the next start.
            onEvent?(.error(error.localizedDescription))
        }
    }

    private func fail(_ error: Error) {
        accepting = false
        onEvent?(.error(error.localizedDescription))
    }

    private func markStopped() {
        lock.lock()
        running = false
        lock.unlock()
    }
}
