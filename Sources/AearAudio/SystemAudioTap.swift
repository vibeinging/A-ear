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

    public init(capacityFrames: Int = Int(AudioSettings.sampleRate)) {
        self.ring = [Float](repeating: 0, count: max(capacityFrames, 1024))
    }

    public var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active
    }

    public func setActive(_ on: Bool) {
        lock.lock()
        active = on
        if !on {
            readIndex = 0
            count = 0
        }
        lock.unlock()
    }

    public func push(_ samples: UnsafePointer<Float>, count incoming: Int) {
        guard incoming > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        guard active else { return }
        let cap = ring.count
        for i in 0..<incoming {
            let writeIndex = (readIndex + count) % cap
            ring[writeIndex] = samples[i]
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
        case tapCreationFailed(OSStatus)
        case aggregateCreationFailed(OSStatus)
        case formatUnavailable
        case ioStartFailed(OSStatus)

        public var errorDescription: String? {
            switch self {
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
        /// All system playback audio, excluding A-ear itself.
        case global
        /// Only the given CoreAudio process object IDs (e.g. Tencent Meeting or Feishu).
        case processes([AudioObjectID])
    }

    private let mixer: SystemAudioMixer
    private let lock = NSLock()
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateID: AudioDeviceID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var converter: AVAudioConverter?
    private var sourceFormat: AVAudioFormat?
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

        let description: CATapDescription
        switch scope {
        case .global:
            let excluded = MeetingDetector.currentProcessObjectID().map { [$0] } ?? []
            description = CATapDescription(monoGlobalTapButExcludeProcesses: excluded)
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
        currentScope = scope
        lock.unlock()

        var createdProcID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(&createdProcID, createdAggID, nil) { [weak self] _, inInputData, _, _, _ in
            self?.handleIO(inputList: inInputData)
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
        currentScope = nil
        lock.unlock()

        if agg != kAudioObjectUnknown {
            if let proc {
                AudioDeviceStop(agg, proc)
                AudioDeviceDestroyIOProcID(agg, proc)
            }
            AudioHardwareDestroyAggregateDevice(agg)
        }
        if tap != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tap)
        }
    }

    private func handleIO(inputList: UnsafePointer<AudioBufferList>) {
        lock.lock()
        guard let sourceFormat, let converter else {
            lock.unlock()
            return
        }
        lock.unlock()

        let firstBuf = inputList.pointee.mBuffers
        let bytesPerFrame = Int(sourceFormat.streamDescription.pointee.mBytesPerFrame)
        guard bytesPerFrame > 0, firstBuf.mDataByteSize > 0, let srcData = firstBuf.mData else { return }
        let frameCount = AVAudioFrameCount(Int(firstBuf.mDataByteSize) / bytesPerFrame)
        guard frameCount > 0,
              let inPCM = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: frameCount) else { return }

        let dstList = inPCM.mutableAudioBufferList
        if let dstData = dstList.pointee.mBuffers.mData {
            memcpy(dstData, srcData, Int(firstBuf.mDataByteSize))
            dstList.pointee.mBuffers.mDataByteSize = firstBuf.mDataByteSize
        }
        inPCM.frameLength = frameCount

        let ratio = AudioSettings.sampleRate / sourceFormat.sampleRate
        let outCap = AVAudioFrameCount((Double(frameCount) * ratio).rounded(.up)) + 32
        guard let outPCM = AVAudioPCMBuffer(pcmFormat: AudioSettings.pcmFormat, frameCapacity: max(outCap, 1)) else { return }

        var consumed = false
        var error: NSError?
        let status = converter.convert(to: outPCM, error: &error) { _, outStatus in
            if consumed { outStatus.pointee = .noDataNow; return nil }
            consumed = true
            outStatus.pointee = .haveData
            return inPCM
        }
        guard status != .error, outPCM.frameLength > 0, let channel = outPCM.floatChannelData?[0] else { return }
        mixer.push(channel, count: Int(outPCM.frameLength))
    }
}
