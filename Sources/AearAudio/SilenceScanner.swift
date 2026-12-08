import Accelerate
import AVFoundation
import AearCore
import Foundation
@preconcurrency import AVFAudio

/// Reads a finished chunk's loudness and hands it to `VoiceActivity`. The recogniser's
/// character timings run straight through pauses, and it happily "hears" fillers in plain
/// noise, so the audio's own energy decides where speech is and where the pauses are.
public enum SilenceScanner {
    public static let windowMS = 20
    /// Rumble below this (desk knocks, HVAC, handling noise) is removed before measuring.
    public static let highPassHz: Double = 100
    /// Frames read per call: big reads keep the AAC decoder and vDSP busy instead of the
    /// per-call overhead (the old scanner read one 20 ms window at a time).
    static let blockSeconds: Double = 2

    /// Speech and pauses of an audio file, counted from its start. `.empty` when the file
    /// cannot be read.
    public static func activity(in fileURL: URL, settings: VoiceActivity.Settings = .standard) -> ActivityReport {
        guard let file = try? AVAudioFile(forReading: fileURL) else { return .empty }
        return activity(in: file, settings: settings)
    }

    /// Reads `file` from its current position to the end and puts the position back afterwards.
    public static func activity(in file: AVAudioFile, settings: VoiceActivity.Settings = .standard) -> ActivityReport {
        let position = file.framePosition
        defer { file.framePosition = position }
        let levels = windowLevels(of: file, windowMS: settings.windowMS)
        return VoiceActivity.analyze(levels: levels, settings: settings)
    }

    /// Only the pauses; kept for callers that need nothing else.
    public static func pauses(in fileURL: URL) -> [PauseSpan] {
        activity(in: fileURL).pauses
    }

    /// The loudness of each window of the first channel, in dBFS, after a rumble high-pass.
    public static func windowLevels(of file: AVAudioFile, windowMS: Int = windowMS) -> [Float] {
        let format = file.processingFormat
        let sampleRate = format.sampleRate
        let window = max(1, Int(sampleRate * Double(max(windowMS, 1)) / 1000))
        // A whole number of windows per read, so no window straddles two reads.
        let windowsPerBlock = max(1, Int(sampleRate * blockSeconds) / window)
        let blockFrames = AVAudioFrameCount(windowsPerBlock * window)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: blockFrames) else { return [] }

        let expected = Int(file.length - file.framePosition) / window + 1
        var levels: [Float] = []
        levels.reserveCapacity(max(expected, 0))
        var samples = [Float](repeating: 0, count: Int(blockFrames))
        var filter = HighPass(cutoff: highPassHz, sampleRate: sampleRate)

        while true {
            buffer.frameLength = 0
            do { try file.read(into: buffer, frameCount: blockFrames) } catch { break }
            let count = Int(buffer.frameLength)
            if count == 0 { break }
            guard PCM.copyFirstChannel(of: buffer, into: &samples) else { break }
            filter.apply(&samples, count: count)
            samples.withUnsafeBufferPointer { pointer in
                var start = 0
                while start < count {
                    let length = min(window, count - start)
                    var meanSquare: Float = 0
                    vDSP_measqv(pointer.baseAddress! + start, 1, &meanSquare, vDSP_Length(length))
                    levels.append(10 * log10(max(meanSquare, 1e-12)))
                    start += length
                }
            }
        }
        return levels
    }
}

/// Second-order Butterworth high-pass, state kept across blocks.
struct HighPass {
    private var setup: vDSP.Biquad<Float>?

    init(cutoff: Double, sampleRate: Double) {
        guard cutoff > 0, sampleRate > cutoff * 2 else { return }
        let omega = 2 * Double.pi * cutoff / sampleRate
        let alpha = sin(omega) / (2 * 0.7071067811865476)
        let cosine = cos(omega)
        let a0 = 1 + alpha
        let b0 = (1 + cosine) / 2 / a0
        let b1 = -(1 + cosine) / a0
        let b2 = (1 + cosine) / 2 / a0
        let a1 = -2 * cosine / a0
        let a2 = (1 - alpha) / a0
        setup = vDSP.Biquad(coefficients: [b0, b1, b2, a1, a2], channelCount: 1, sectionCount: 1, ofType: Float.self)
    }

    mutating func apply(_ samples: inout [Float], count: Int) {
        guard setup != nil, count > 0 else { return }
        if count == samples.count {
            setup!.apply(input: samples, output: &samples)
        } else {
            let slice = Array(samples[0..<count])
            var output = slice
            setup!.apply(input: slice, output: &output)
            samples.replaceSubrange(0..<count, with: output)
        }
    }
}

/// Sample access whatever the PCM format of a buffer.
enum PCM {
    /// Copies the first channel as Float into `target` (grown if needed). False for formats
    /// with no sample access.
    static func copyFirstChannel(of buffer: AVAudioPCMBuffer, into target: inout [Float]) -> Bool {
        let count = Int(buffer.frameLength)
        if target.count < count { target = [Float](repeating: 0, count: count) }
        let stride = vDSP_Stride(buffer.stride)
        if let channel = buffer.floatChannelData {
            target.withUnsafeMutableBufferPointer { out in
                if stride == 1 {
                    out.baseAddress!.update(from: channel[0], count: count)
                } else {
                    let source = channel[0]
                    for index in 0..<count { out[index] = source[index * stride] }
                }
            }
            return true
        }
        if let channel = buffer.int16ChannelData {
            target.withUnsafeMutableBufferPointer { out in
                vDSP_vflt16(channel[0], stride, out.baseAddress!, 1, vDSP_Length(count))
                var scale: Float = 1 / 32768
                vDSP_vsmul(out.baseAddress!, 1, &scale, out.baseAddress!, 1, vDSP_Length(count))
            }
            return true
        }
        if let channel = buffer.int32ChannelData {
            target.withUnsafeMutableBufferPointer { out in
                vDSP_vflt32(channel[0], stride, out.baseAddress!, 1, vDSP_Length(count))
                var scale: Float = 1 / 2_147_483_648
                vDSP_vsmul(out.baseAddress!, 1, &scale, out.baseAddress!, 1, vDSP_Length(count))
            }
            return true
        }
        return false
    }

    /// RMS level of the first channel in dBFS, or nil for formats with no sample access.
    static func levelDB(of buffer: AVAudioPCMBuffer) -> Float? {
        let count = Int(buffer.frameLength)
        guard count > 0 else { return nil }
        let stride = vDSP_Stride(buffer.stride)
        var meanSquare: Float = 0
        if let channel = buffer.floatChannelData {
            vDSP_measqv(channel[0], stride, &meanSquare, vDSP_Length(count))
        } else if let channel = buffer.int16ChannelData {
            var sum: Float = 0
            let pointer = channel[0]
            for index in 0..<count {
                let value = Float(pointer[index * Int(stride)])
                sum += value * value
            }
            meanSquare = sum / Float(count) / (32768 * 32768)
        } else if let channel = buffer.int32ChannelData {
            var sum: Double = 0
            let pointer = channel[0]
            for index in 0..<count {
                let value = Double(pointer[index * Int(stride)]) / 2_147_483_648
                sum += value * value
            }
            meanSquare = Float(sum / Double(count))
        } else {
            return nil
        }
        return 10 * log10(max(meanSquare, 1e-12))
    }
}
