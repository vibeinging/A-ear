import AVFoundation
import Foundation
import XCTest

final class AACResamplingTests: XCTestCase {
    func testResampling48kTo16kAACPreservesExactDuration() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("aear-aac-resample-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let inputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let pcm16kFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let converter = try XCTUnwrap(AVAudioConverter(from: inputFormat, to: pcm16kFormat))

        let aacSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 24_000,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
        ]

        do {
            let outputFile = try AVAudioFile(
                forWriting: tmp,
                settings: aacSettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )

            let totalSeconds = 3.0
            let totalFrames = Int(inputFormat.sampleRate * totalSeconds)
            let chunkSize: AVAudioFrameCount = 4096
            var remaining = totalFrames
            var sampleOffset = 0

            while remaining > 0 {
                let count = AVAudioFrameCount(min(Int(chunkSize), remaining))
                let inBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: count))
                inBuffer.frameLength = count
                let ptr = try XCTUnwrap(inBuffer.floatChannelData?[0])
                for i in 0..<Int(count) {
                    let t = Double(sampleOffset + i) / inputFormat.sampleRate
                    ptr[i] = Float(sin(2 * Double.pi * 440.0 * t)) * 0.25
                }
                sampleOffset += Int(count)
                remaining -= Int(count)

                let ratio = pcm16kFormat.sampleRate / inputFormat.sampleRate
                let outCap = AVAudioFrameCount((Double(count) * ratio).rounded(.up)) + 64
                let outBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: pcm16kFormat, frameCapacity: outCap))
                var consumed = false
                var err: NSError?
                let status = converter.convert(to: outBuffer, error: &err) { _, outStatus in
                    if consumed {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    consumed = true
                    outStatus.pointee = .haveData
                    return inBuffer
                }
                XCTAssertNotEqual(status, .error)
                XCTAssertNil(err)
                XCTAssertGreaterThan(outBuffer.frameLength, 0)
                try outputFile.write(from: outBuffer)
            }
        }

        let verifyFile = try AVAudioFile(forReading: tmp)
        let actualDuration = Double(verifyFile.length) / verifyFile.fileFormat.sampleRate
        XCTAssertEqual(verifyFile.fileFormat.sampleRate, 16_000, accuracy: 1.0)
        XCTAssertEqual(actualDuration, 3.0, accuracy: 0.2, "Expected ~3.0s 16kHz AAC, got \(actualDuration)s (regression to 3x slow-motion if ~9s)")
    }
}
