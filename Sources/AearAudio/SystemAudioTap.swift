import AVFoundation
import CoreAudio
import Foundation
@preconcurrency import AVFAudio

/// Thread-safe ring buffer holding 16 kHz mono Float32 system audio samples, mixed smoothly into
/// the microphone PCM stream on `AudioRecorder`'s writer queue.
public final class SystemAudioMixer: @unchecked Sendable {
    private let lock = NSLock()
    /// 1 second ring buffer at 16 kHz.
    private var ring: [Float]
    private var readIndex = 0
    private var count = 0
    private var active = false
    private var nonZeroFrames: Int64 = 0
    private var peakAmplitude: Float = 0

    public init(capacityFrames: Int = Int(AudioSettings.sampleRate)) {
        self.ring = [Float](repeating: 0, count: max(capacityFrames, 1024))
    }

    public var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active
    }

    public var hasNonZeroAudio: Bool {
        lock.lock()
        defer { lock.unlock() }
        return nonZeroFrames > 0
    }

    public var recentPeak: Float {
        lock.lock()
        defer { lock.unlock() }
        return peakAmplitude
    }

    public func consumeRecentPeak() -> (peak: Float, hasNonZero: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let peak = peakAmplitude
        peakAmplitude = 0
        return (peak, nonZeroFrames > 0)
    }

    public func setActive(_ on: Bool) {
        lock.lock()
        active = on
        if !on {
            readIndex = 0
            count = 0
        }
        nonZeroFrames = 0
        peakAmplitude = 0
        lock.unlock()
    }

    public func push(_ samples: UnsafePointer<Float>, count incoming: Int) {
        guard incoming > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        guard active else { return }
        let cap = ring.count
        for i in 0..<incoming {
            let sample = samples[i]
            let mag = abs(sample)
            if mag > 1e-6 {
                nonZeroFrames += 1
                if mag > peakAmplitude { peakAmplitude = mag }
            }
            let writeIndex = (readIndex + count) % cap
            ring[writeIndex] = sample
            if count == cap {
                readIndex = (readIndex + 1) % cap
            } else {
                count += 1
            }
        }
    }

    /// Mixes available system audio into `micBuffer` (16 kHz mono Float32) in place.
    /// Applies soft clipping (`tanh`) when peaks approach 1.0 so loud speakers + mic never distort.
    public func mix(into micBuffer: AVAudioPCMBuffer) {
        guard let dst = micBuffer.floatChannelData?[0], micBuffer.frameLength > 0 else { return }
        let frames = Int(micBuffer.frameLength)
        lock.lock()
        guard active, count > 0 else {
            lock.unlock()
            return
        }
        let toMix = min(frames, count)
        let cap = ring.count
        for i in 0..<toMix {
            let sys = ring[readIndex]
            readIndex = (readIndex + 1) % cap
            let sum = dst[i] + sys
            dst[i] = abs(sum) > 0.85 ? tanh(sum) : sum
        }
        count -= toMix
        lock.unlock()
    }

    /// Pops up to `frames` system audio samples into `destination` (zero-padding any remainder).
    /// Returns `true` if system audio capture is currently active.
    @discardableResult
    public func pop(into destination: UnsafeMutablePointer<Float>, frames: Int) -> Bool {
        guard frames > 0 else { return isActive }
        lock.lock()
        let isOn = active
        let toRead = isOn ? min(frames, count) : 0
        let cap = ring.count
        for i in 0..<toRead {
            destination[i] = ring[readIndex]
            readIndex = (readIndex + 1) % cap
        }
        if toRead > 0 { count -= toRead }
        lock.unlock()
        if toRead < frames {
            destination.advanced(by: toRead).initialize(repeating: 0, count: frames - toRead)
        }
        return isOn
    }
}

/// Captures macOS system playback audio (either all system audio excluding A-ear, or only a
/// specific meeting app's processes) using CoreAudio Process Tap (`AudioHardwareCreateProcessTap`).
///
/// Uses the lightweight "System Audio Recording Only" permission (`NSAudioCaptureUsageDescription`),
/// not full Screen Recording.
public final class SystemAudioTap: @unchecked Sendable {
    public enum Failure: Error, LocalizedError {
        case unsupportedOS
        case tapCreationFailed(OSStatus)
        case aggregateCreationFailed(OSStatus)
        case formatUnavailable
        case ioStartFailed(OSStatus)

        public var errorDescription: String? {
            switch self {
            case .unsupportedOS:
                return "当前系统版本较低，采集电脑系统声音需升级至 macOS 14.2 或更高版本"
            case .tapCreationFailed(let s):
                return "无法开启系统声音采集（CoreAudio \(s)），请在「系统设置 › 隐私与安全性 › 仅系统音频录制」允许 A-ear"
            case .aggregateCreationFailed(let s):
                return "无法创建系统音频汇聚设备（CoreAudio \(s)）"
            case .formatUnavailable:
                return "无法读取系统音频采集格式"
            case .ioStartFailed(let s):
                return "无法启动系统音频采集（CoreAudio \(s)）"
            }
        }
    }

    public enum Scope: Equatable, Sendable {
        /// All system playback audio, excluding A-ear itself (used for permission/signal self-test).
        case global
        /// All system playback audio, excluding the sorted CoreAudio process object IDs
        /// (A-ear + music/video/alert apps + optional idle browsers).
        case excluding([AudioObjectID])
        /// Only the given CoreAudio process object IDs (e.g. Tencent Meeting or Feishu).
        case processes([AudioObjectID])

        public static func filteredCalls(excludeIdleBrowsers: Bool) -> Scope {
            .excluding(MeetingDetector.excludedSystemAudioProcessObjectIDs(excludeIdleBrowsers: excludeIdleBrowsers))
        }
    }

    private let mixer: SystemAudioMixer
    private let lock = NSLock()
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateID: AudioDeviceID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var converter: AVAudioConverter?
    private var sourceFormat: AVAudioFormat?
    private var inScratch: AVAudioPCMBuffer?
    private var outScratch: AVAudioPCMBuffer?
    private var currentScope: Scope?

    public init(mixer: SystemAudioMixer) {
        self.mixer = mixer
    }

    deinit {
        stop()
    }

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ioProcID != nil
    }

    public var activeScope: Scope? {
        lock.lock()
        defer { lock.unlock() }
        return currentScope
    }

    /// Starts tapping system audio into `mixer`. If already running with the same scope, does nothing.
    public func start(scope: Scope) throws {
        lock.lock()
        if ioProcID != nil, currentScope == scope {
            lock.unlock()
            return
        }
        lock.unlock()

        stop()

        guard #available(macOS 14.2, *) else {
            throw Failure.unsupportedOS
        }

        let description: CATapDescription
        switch scope {
        case .global:
            let excluded = MeetingDetector.currentProcessObjectID().map { [$0] } ?? []
            description = CATapDescription(monoGlobalTapButExcludeProcesses: excluded)
        case .excluding(let ids):
            let fallback = ids.isEmpty ? (MeetingDetector.currentProcessObjectID().map { [$0] } ?? []) : ids
            description = CATapDescription(monoGlobalTapButExcludeProcesses: fallback)
        case .processes(let ids):
            if ids.isEmpty {
                let excluded = MeetingDetector.currentProcessObjectID().map { [$0] } ?? []
                description = CATapDescription(monoGlobalTapButExcludeProcesses: excluded)
            } else {
                description = CATapDescription(monoMixdownOfProcesses: ids)
            }
        }
        description.name = "A-ear System Audio Tap"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var createdTapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(description, &createdTapID)
        guard tapStatus == noErr, createdTapID != kAudioObjectUnknown else {
            throw Failure.tapCreationFailed(tapStatus)
        }

        // Query tap's stream format before building the aggregate device.
        var streamDesc = AudioStreamBasicDescription()
        var descSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var fmtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let fmtStatus = AudioObjectGetPropertyData(createdTapID, &fmtAddr, 0, nil, &descSize, &streamDesc)
        guard fmtStatus == noErr, let tapFormat = AVAudioFormat(streamDescription: &streamDesc),
              let conv = AVAudioConverter(from: tapFormat, to: AudioSettings.pcmFormat) else {
            AudioHardwareDestroyProcessTap(createdTapID)
            throw Failure.formatUnavailable
        }

        let ratio = AudioSettings.sampleRate / max(tapFormat.sampleRate, 1)
        let inCap: AVAudioFrameCount = 4096
        let outCap = AVAudioFrameCount((Double(inCap) * ratio).rounded(.up)) + 64
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: tapFormat, frameCapacity: inCap),
              let outBuf = AVAudioPCMBuffer(pcmFormat: AudioSettings.pcmFormat, frameCapacity: max(outCap, 512)) else {
            AudioHardwareDestroyProcessTap(createdTapID)
            throw Failure.formatUnavailable
        }

        let aggUID = "com.four.aear.systap.\(UUID().uuidString)"
        let tapUID = description.uuid.uuidString
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "A-ear System Audio",
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUID,
                    kAudioSubTapDriftCompensationKey: true,
                ]
            ],
        ]

        var createdAggID = AudioDeviceID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &createdAggID)
        guard aggStatus == noErr, createdAggID != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(createdTapID)
            throw Failure.aggregateCreationFailed(aggStatus)
        }

        lock.lock()
        tapID = createdTapID
        aggregateID = createdAggID
        sourceFormat = tapFormat
        converter = conv
        inScratch = inBuf
        outScratch = outBuf
        currentScope = scope
        lock.unlock()

        let mixer = self.mixer
        let box = RealtimeTapContext(format: tapFormat, converter: conv, inBuf: inBuf, outBuf: outBuf, mixer: mixer)
        var createdProcID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(&createdProcID, createdAggID, nil) { _, inInputData, _, _, _ in
            Self.handleIO(inputList: inInputData, context: box)
        }
        guard procStatus == noErr, let procID = createdProcID else {
            stop()
            throw Failure.ioStartFailed(procStatus)
        }

        lock.lock()
        ioProcID = procID
        lock.unlock()

        mixer.setActive(true)
        let startStatus = AudioDeviceStart(createdAggID, procID)
        if startStatus != noErr {
            stop()
            throw Failure.ioStartFailed(startStatus)
        }
    }

    /// Probes macOS System Audio Capture permission (triggering the native TCC prompt if unset)
    /// and checks whether non-zero system playback samples arrive within `durationSeconds`.
    public static func probePermissionAndSignal(durationSeconds: TimeInterval = 1.5) async throws -> Bool {
        let probeMixer = SystemAudioMixer()
        let probeTap = SystemAudioTap(mixer: probeMixer)
        try probeTap.start(scope: .global)
        defer { probeTap.stop() }
        let ns = UInt64(max(0.2, durationSeconds) * 1_000_000_000)
        try? await Task.sleep(nanoseconds: ns)
        return probeMixer.hasNonZeroAudio
    }

    public func stop() {
        mixer.setActive(false)
        lock.lock()
        let agg = aggregateID
        let tap = tapID
        let proc = ioProcID
        aggregateID = kAudioObjectUnknown
        tapID = kAudioObjectUnknown
        ioProcID = nil
        converter = nil
        sourceFormat = nil
        inScratch = nil
        outScratch = nil
        currentScope = nil
        lock.unlock()

        if agg != kAudioObjectUnknown {
            if let proc {
                AudioDeviceStop(agg, proc)
                AudioDeviceDestroyIOProcID(agg, proc)
            }
            AudioHardwareDestroyAggregateDevice(agg)
        }
        if #available(macOS 14.2, *), tap != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tap)
        }
    }

    private final class RealtimeTapContext: @unchecked Sendable {
        let format: AVAudioFormat
        let converter: AVAudioConverter
        let inBuf: AVAudioPCMBuffer
        let outBuf: AVAudioPCMBuffer
        let mixer: SystemAudioMixer
        let bytesPerFrame: Int

        init(
            format: AVAudioFormat,
            converter: AVAudioConverter,
            inBuf: AVAudioPCMBuffer,
            outBuf: AVAudioPCMBuffer,
            mixer: SystemAudioMixer
        ) {
            self.format = format
            self.converter = converter
            self.inBuf = inBuf
            self.outBuf = outBuf
            self.mixer = mixer
            self.bytesPerFrame = max(1, Int(format.streamDescription.pointee.mBytesPerFrame))
        }
    }

    private static func handleIO(inputList: UnsafePointer<AudioBufferList>, context: RealtimeTapContext) {
        let numBuffers = Int(inputList.pointee.mNumberBuffers)
        guard numBuffers > 0 else { return }

        let srcBuffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputList))
        let dstBuffers = UnsafeMutableAudioBufferListPointer(context.inBuf.mutableAudioBufferList)
        let copyCount = min(srcBuffers.count, dstBuffers.count)
        guard copyCount > 0 else { return }

        let firstSize = Int(srcBuffers[0].mDataByteSize)
        guard firstSize > 0 else { return }
        let rawFrames = firstSize / context.bytesPerFrame
        guard rawFrames > 0 else { return }
        let clampedFrames = min(rawFrames, Int(context.inBuf.frameCapacity))
        guard clampedFrames > 0 else { return }
        let clampedBytes = clampedFrames * context.bytesPerFrame

        for idx in 0..<copyCount {
            let src = srcBuffers[idx]
            guard let srcData = src.mData, let dstData = dstBuffers[idx].mData else { continue }
            let toCopy = min(Int(src.mDataByteSize), clampedBytes)
            guard toCopy > 0 else { continue }
            memcpy(dstData, srcData, toCopy)
            dstBuffers[idx].mDataByteSize = UInt32(toCopy)
        }
        context.inBuf.frameLength = AVAudioFrameCount(clampedFrames)
        context.outBuf.frameLength = 0

        var consumed = false
        var error: NSError?
        let status = context.converter.convert(to: context.outBuf, error: &error) { _, outStatus in
            if consumed { outStatus.pointee = .noDataNow; return nil }
            consumed = true
            outStatus.pointee = .haveData
            return context.inBuf
        }
        guard status != .error, context.outBuf.frameLength > 0, let channel = context.outBuf.floatChannelData?[0] else {
            return
        }
        context.mixer.push(channel, count: Int(context.outBuf.frameLength))
    }
}
