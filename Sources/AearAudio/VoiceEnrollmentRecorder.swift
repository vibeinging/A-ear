import AVFoundation
import AearCore
import Foundation
@preconcurrency import AVFAudio

/// Short-lived microphone recorder (e.g. 8 seconds) that captures 16 kHz mono Float32 samples
/// for voiceprint enrollment while emitting live RMS levels.
public final class VoiceEnrollmentRecorder: @unchecked Sendable {
    private static let machSecondsPerTick: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        guard info.denom > 0 else { return 1e-9 }
        return Double(info.numer) / Double(info.denom) / 1_000_000_000
    }()
    private static let levelIntervalTicks: UInt64 = UInt64(0.08 / machSecondsPerTick)

    private let lock = NSLock()
    private var source: EngineCaptureSource?
    private var converter: AVAudioConverter?
    private var samples: [Float] = []
    private var running = false
    private var lastLevelHostTime: UInt64 = 0

    public var onLevel: (@Sendable (Float) -> Void)?

    public init() {}

    public func start(deviceUID: String? = nil) throws {
        lock.lock()
        guard !running else {
            lock.unlock()
            return
        }
        samples.removeAll(keepingCapacity: true)
        converter = nil
        lastLevelHostTime = 0
        running = true
        lock.unlock()

        let capture = EngineCaptureSource(deviceUID: deviceUID)
        do {
            try capture.start { [weak self] buffer, _ in
                self?.consume(buffer)
            }
            lock.lock()
            source = capture
            lock.unlock()
        } catch {
            lock.lock()
            running = false
            source = nil
            lock.unlock()
            throw error
        }
    }

    public func stopAndCollect() -> [Float] {
        lock.lock()
        let activeSource = source
        source = nil
        running = false
        lock.unlock()

        activeSource?.stop()

        lock.lock()
        let collected = samples
        samples.removeAll(keepingCapacity: false)
        converter = nil
        lock.unlock()
        return collected
    }

    public func cancel() {
        _ = stopAndCollect()
    }

    private func consume(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }

        // Compute RMS level in dBFS on the raw buffer for instant UI waveform feedback (~12 Hz max).
        if let onLevel, let channel = buffer.floatChannelData?[0] {
            let now = mach_absolute_time()
            if lastLevelHostTime == 0 || now &- lastLevelHostTime >= Self.levelIntervalTicks {
                lastLevelHostTime = now
                var sum: Float = 0
                let count = Int(buffer.frameLength)
                for i in 0..<count {
                    let s = channel[i]
                    sum += s * s
                }
                let rms = (sum / Float(count)).squareRoot()
                onLevel(20 * log10(max(rms, 1e-5)))
            }
        }

        let target = AudioSettings.pcmFormat
        let sourceFormat = buffer.format

        lock.lock()
        guard running else {
            lock.unlock()
            return
        }
        if sourceFormat.sampleRate == target.sampleRate,
           sourceFormat.channelCount == 1,
           sourceFormat.commonFormat == .pcmFormatFloat32,
           let channel = buffer.floatChannelData?[0] {
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            lock.unlock()
            return
        }

        if converter == nil || converter?.inputFormat != sourceFormat {
            converter = AVAudioConverter(from: sourceFormat, to: target)
        }
        guard let converter else {
            lock.unlock()
            return
        }
        let ratio = target.sampleRate / max(1, sourceFormat.sampleRate)
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 256
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
            lock.unlock()
            return
        }
        var consumed = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if consumed {
                status.pointee = .endOfStream
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
        if error == nil, let channel = output.floatChannelData?[0], output.frameLength > 0 {
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
        }
        lock.unlock()
    }
}
