import AudioToolbox
import AVFoundation
import CoreAudio
import AearCore
@preconcurrency import AVFAudio

/// Where a recorder's audio comes from. A source hands over buffers until `stop()`;
/// how they are produced — a microphone or a file — is its own business.
public protocol CaptureSource: AnyObject, Sendable {
    /// Shown in the event log and on each sealed chunk.
    var deviceName: String { get }
    /// The format every delivered buffer has, valid before `start`.
    var format: AVAudioFormat { get }
    func start(_ handler: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void) throws
    func stop()
}

/// Captures audio from either a specifically chosen macOS input device (by CoreAudio UID)
/// or the system's default input device using a pure input-only CoreAudio `AUHAL` (`HALOutput`)
/// AudioUnit (`EnableIO(input = 1, output = 0)`).
///
/// Why pure input-only `AUHAL`:
/// 1. Never binds any output device, so switching speakers/HDMI/headphones cannot stall a 16 kHz
///    Bluetooth mic.
/// 2. Bypasses `AVCaptureSession` / `CoreMediaIO`, eliminating `Cannot use <Bluetooth Mic>` errors
///    on pause/resume or hot-plug device switches.
/// 3. Clean `AudioOutputUnitStop` + `AudioComponentInstanceDispose` allows instant start/stop/switch.
public final class EngineCaptureSource: CaptureSource, @unchecked Sendable {
    public enum Failure: Error, LocalizedError, Equatable {
        case noInputDevice
        case cannotSelectDevice(String)
        case cannotStart(String)

        public var errorDescription: String? {
            switch self {
            case .noInputDevice: return "没有输入设备：这台 Mac 没有内置麦克风，也没有连接麦克风"
            case .cannotSelectDevice(let reason): return "无法切换到指定收音设备：\(reason)"
            case .cannotStart(let reason): return "无法启动音频采集：\(reason)"
            }
        }
    }

    private let preferredDeviceUID: String?
    private let lock = NSLock()
    private var audioUnit: AudioUnit?
    private var activeDeviceID: AudioDeviceID = 0
    private var activeDeviceName: String
    private var captureFormat: AVAudioFormat
    private var handler: (@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)?
    private var aliveListenerBlock: AudioObjectPropertyListenerBlock?
    private var renderBuffer: AVAudioPCMBuffer?

    /// Called when the bound input device disconnects or stops being alive.
    public var onConfigurationChange: (@Sendable () -> Void)?

    public init(deviceUID: String? = nil) {
        self.preferredDeviceUID = deviceUID
        let resolved = Self.resolveDevice(preferredUID: deviceUID)
        self.activeDeviceName = resolved?.name ?? AudioDevices.defaultInputName
        let sr = resolved.flatMap { Self.nominalSampleRate(of: $0.deviceID) } ?? AudioSettings.sampleRate
        self.captureFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sr > 0 ? sr : AudioSettings.sampleRate,
            channels: 1,
            interleaved: false
        )!
    }

    public var deviceName: String {
        lock.lock()
        defer { lock.unlock() }
        return activeDeviceName
    }

    public var format: AVAudioFormat {
        lock.lock()
        defer { lock.unlock() }
        return captureFormat
    }

    public func start(_ handler: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void) throws {
        stop()

        guard let chosen = Self.resolveDevice(preferredUID: preferredDeviceUID) else {
            throw Failure.noInputDevice
        }

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let comp = AudioComponentFindNext(nil, &desc) else {
            throw Failure.cannotStart("系统缺少 HALOutput 音频组件")
        }

        var createdUnit: AudioUnit?
        let newStatus = AudioComponentInstanceNew(comp, &createdUnit)
        guard newStatus == noErr, let unit = createdUnit else {
            throw Failure.cannotStart("创建音频单元失败（OSStatus \(newStatus)）")
        }

        func cleanupUnit() {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }

        // Pure input-only mode: enable input on bus 1, disable output on bus 0.
        var enableInput: UInt32 = 1
        var disableOutput: UInt32 = 0
        let inStatus = AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
            &enableInput, UInt32(MemoryLayout<UInt32>.size)
        )
        let outStatus = AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
            &disableOutput, UInt32(MemoryLayout<UInt32>.size)
        )
        guard inStatus == noErr, outStatus == noErr else {
            cleanupUnit()
            throw Failure.cannotStart("配置单向输入模式失败（\(inStatus)/\(outStatus)）")
        }

        // Bind to the chosen CoreAudio input device.
        var devID = chosen.deviceID
        let devStatus = AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
            &devID, UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard devStatus == noErr else {
            cleanupUnit()
            throw Failure.cannotSelectDevice("\(chosen.name)（OSStatus \(devStatus)）")
        }

        // Read hardware sample rate and configure mono Float32 output from bus 1.
        var hwFormat = AudioStreamBasicDescription()
        var hwSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let hwStatus = AudioUnitGetProperty(
            unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1,
            &hwFormat, &hwSize
        )
        let sampleRate = (hwStatus == noErr && hwFormat.mSampleRate > 0) ? hwFormat.mSampleRate : AudioSettings.sampleRate
        var clientFormat = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let fmtStatus = AudioUnitSetProperty(
            unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
            &clientFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        guard fmtStatus == noErr else {
            cleanupUnit()
            throw Failure.cannotStart("设置采集格式失败（OSStatus \(fmtStatus)）")
        }

        guard let avFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            cleanupUnit()
            throw Failure.cannotStart("无法构建音频格式")
        }

        lock.lock()
        self.audioUnit = unit
        self.activeDeviceID = chosen.deviceID
        self.activeDeviceName = chosen.name
        self.captureFormat = avFormat
        self.handler = handler
        lock.unlock()

        // Install input render callback.
        var callback = AURenderCallbackStruct(
            inputProc: { refCon, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, _ -> OSStatus in
                let source = Unmanaged<EngineCaptureSource>.fromOpaque(refCon).takeUnretainedValue()
                return source.handleInput(
                    flags: ioActionFlags,
                    timeStamp: inTimeStamp,
                    busNumber: inBusNumber,
                    numberFrames: inNumberFrames
                )
            },
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        let cbStatus = AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
            &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        guard cbStatus == noErr else {
            stop()
            throw Failure.cannotStart("安装采集回调失败（OSStatus \(cbStatus)）")
        }

        let initStatus = AudioUnitInitialize(unit)
        guard initStatus == noErr else {
            stop()
            throw Failure.cannotStart("初始化音频采集失败（OSStatus \(initStatus)）")
        }

        let startStatus = AudioOutputUnitStart(unit)
        guard startStatus == noErr else {
            stop()
            throw Failure.cannotStart("启动音频采集失败（OSStatus \(startStatus)）")
        }

        installDeviceAliveListener(deviceID: chosen.deviceID)
    }

    public func stop() {
        lock.lock()
        let unit = audioUnit
        let devID = activeDeviceID
        let listener = aliveListenerBlock
        audioUnit = nil
        activeDeviceID = 0
        aliveListenerBlock = nil
        handler = nil
        lock.unlock()

        if let listener, devID != 0 {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsAlive,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(devID, &addr, DispatchQueue.global(qos: .utility), listener)
        }
        if let unit {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
        lock.lock()
        renderBuffer = nil
        lock.unlock()
    }

    deinit {
        stop()
    }

    // MARK: - Render Callback

    private func handleInput(
        flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        timeStamp: UnsafePointer<AudioTimeStamp>,
        busNumber: UInt32,
        numberFrames: UInt32
    ) -> OSStatus {
        guard numberFrames > 0 else { return noErr }
        lock.lock()
        guard let unit = audioUnit, let currentHandler = handler else {
            lock.unlock()
            return noErr
        }
        let fmt = captureFormat
        lock.unlock()

        let count = Int(numberFrames)
        let pcm: AVAudioPCMBuffer
        if let existing = renderBuffer, existing.format == fmt, existing.frameCapacity >= numberFrames {
            pcm = existing
        } else {
            guard let allocated = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: max(numberFrames, 2048)) else {
                return noErr
            }
            renderBuffer = allocated
            pcm = allocated
        }
        guard let dst = pcm.floatChannelData?[0] else { return noErr }
        pcm.frameLength = numberFrames

        var abl = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(
                mNumberChannels: 1,
                mDataByteSize: UInt32(count * MemoryLayout<Float>.size),
                mData: UnsafeMutableRawPointer(dst)
            )
        )
        let renderStatus = AudioUnitRender(unit, flags, timeStamp, busNumber, numberFrames, &abl)
        guard renderStatus == noErr else { return renderStatus }
        pcm.frameLength = numberFrames

        let hostTime = timeStamp.pointee.mHostTime != 0 ? timeStamp.pointee.mHostTime : mach_absolute_time()
        let avTime = AVAudioTime(hostTime: hostTime, sampleTime: 0, atRate: fmt.sampleRate)
        currentHandler(pcm, avTime)
        return noErr
    }

    // MARK: - Device Selection & Disconnect Monitoring

    /// Picks the best input device:
    /// 1. Explicitly selected UID (if connected)
    /// 2. System default input if it is a real physical mic
    /// 3. First available physical mic (skips broken virtual drivers like WeMeet/TRTC)
    /// 4. Only falls back to a virtual device if the user explicitly chose it or no physical mic exists.
    private static func resolveDevice(preferredUID: String?) -> InputDevice? {
        let all = AudioDevices.inputs()
        guard !all.isEmpty else { return nil }
        if let uid = preferredUID, let exact = all.first(where: { $0.uid == uid }) {
            return exact
        }
        if let sysDefault = all.first(where: { $0.isDefault && !$0.isVirtual }) {
            return sysDefault
        }
        if let firstPhysical = all.first(where: { !$0.isVirtual }) {
            return firstPhysical
        }
        return all.first(where: { $0.isDefault }) ?? all.first
    }

    private static func nominalSampleRate(of deviceID: AudioDeviceID) -> Double? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate) == noErr, rate > 0 else {
            return nil
        }
        return rate
    }

    private func installDeviceAliveListener(deviceID: AudioDeviceID) {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.onConfigurationChange?()
        }
        if AudioObjectAddPropertyListenerBlock(deviceID, &addr, DispatchQueue.global(qos: .utility), block) == noErr {
            lock.lock()
            aliveListenerBlock = block
            lock.unlock()
        }
    }
}

/// Replays an audio file as if it were the input device, at real time unless `speed` says
/// otherwise (2 = twice as fast, 0 = as fast as the disk allows). This lets the recording
/// pipeline run on a Mac that has no microphone, always through the real code path.
public final class FileCaptureSource: CaptureSource, @unchecked Sendable {
    public enum Failure: Error, LocalizedError {
        case cannotOpen(String)

        public var errorDescription: String? {
            switch self {
            case .cannotOpen(let reason): return "无法读取音频文件：\(reason)"
            }
        }
    }

    private static let framesPerBuffer: AVAudioFrameCount = 4096

    public let format: AVAudioFormat
    public let deviceName: String
    private let file: AVAudioFile
    private let speed: Double
    /// Start over at the end of the file instead of finishing — for hours-long verification runs.
    private let repeatForever: Bool
    private let queue = DispatchQueue(label: "com.four.aear.file-source", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var handler: (@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)?

    public init(fileURL: URL, speed: Double = 1, repeatForever: Bool = false) throws {
        do {
            file = try AVAudioFile(forReading: fileURL)
        } catch {
            throw Failure.cannotOpen("\(fileURL.lastPathComponent)：\(error.localizedDescription)")
        }
        format = file.processingFormat
        deviceName = "文件回放 \(fileURL.lastPathComponent)"
        self.speed = max(0, speed)
        self.repeatForever = repeatForever
    }

    public func start(_ handler: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void) throws {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.framesPerBuffer) else {
            throw Failure.cannotOpen("无法分配缓冲区")
        }
        self.handler = handler
        let timer = DispatchSource.makeTimerSource(queue: queue)
        // A little slower than the buffer length keeps a real-time pace slightly behind playback.
        let secondsPerBuffer = speed > 0 ? Double(Self.framesPerBuffer) / format.sampleRate / speed : 0.002
        timer.schedule(deadline: .now(), repeating: max(secondsPerBuffer, 0.002), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.deliver(buffer) }
        self.timer = timer
        timer.resume()
    }

    public func stop() {
        timer?.cancel()
        timer = nil
        handler = nil
    }

    // MARK: - Internals

    private func deliver(_ buffer: AVAudioPCMBuffer) {
        // Unpaced replay reads a burst per tick instead of one buffer.
        let burst = speed > 0 ? 1 : 64
        for _ in 0..<burst {
            buffer.frameLength = 0
            do {
                try file.read(into: buffer, frameCount: Self.framesPerBuffer)
            } catch {
                stop()
                return
            }
            if buffer.frameLength == 0 {
                if repeatForever {
                    file.framePosition = 0
                    continue
                }
                stop()
                return
            }
            let time = AVAudioTime(hostTime: mach_absolute_time(), sampleTime: 0, atRate: format.sampleRate)
            handler?(buffer, time)
        }
    }
}
