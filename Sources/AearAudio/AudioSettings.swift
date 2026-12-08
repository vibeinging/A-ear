import AVFoundation
import AearCore

/// The one audio format every chunk is stored in.
public enum AudioSettings {
    public static let sampleRate: Double = 16_000
    public static let bitRate: Int = 32_000
    public static let stereoBitRate: Int = 48_000
    public static let fileExtension = ChunkFileName.compressedExtension

    /// PCM format the writer and the transcriber exchange (mono).
    public static let pcmFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: sampleRate,
        channels: 1,
        interleaved: false
    )!

    /// Dual-track stereo PCM format used during meetings (Left = local mic, Right = system audio).
    public static let stereoPCMFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: sampleRate,
        channels: 2,
        interleaved: false
    )!

    public static func pcmFormat(channels: AVAudioChannelCount) -> AVAudioFormat {
        channels >= 2 ? stereoPCMFormat : pcmFormat
    }

    /// AAC-LC settings handed to AVAudioFile when a finished chunk is compressed.
    public static let encoderSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: 1,
        AVEncoderBitRateKey: bitRate,
    ]

    public static let stereoEncoderSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: 2,
        AVEncoderBitRateKey: stereoBitRate,
    ]

    public static func encoderSettings(channels: AVAudioChannelCount) -> [String: Any] {
        channels >= 2 ? stereoEncoderSettings : encoderSettings
    }

    /// A chunk is written as plain PCM while it is being recorded. Compressed formats only
    /// become readable once the file is closed properly, so a crash or force quit would take
    /// the whole chunk with it; PCM written so far stays readable to the frame.
    public static let liveFileExtension = ChunkFileName.liveExtension
    public static let liveSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
    ]

    public static func liveSettings(channels: AVAudioChannelCount) -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: Int(max(1, min(channels, 2))),
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
    }
}
