import AVFoundation
import AearCore

public enum ChunkWriterError: Error {
    case closed
    case unexpectedFormat
}

/// Writes converted PCM into the live file of one chunk while it is being recorded.
/// Supports 1-channel mono (mic only) and 2-channel stereo (Left = local mic, Right = system audio).
/// Buffers ~3 seconds of audio in memory before flushing to disk so 85 ms capture callbacks do not
/// rewrite the CAF header page 12 times per second.
public final class ChunkWriter {
    public let url: URL
    public let channels: AVAudioChannelCount
    private let expectedFormat: AVAudioFormat
    private var file: AVAudioFile?
    private let stagingBuffer: AVAudioPCMBuffer?
    private var stagedFrames: AVAudioFrameCount = 0
    private let flushThresholdFrames: AVAudioFrameCount = 48_000
    public private(set) var framesWritten: Int64 = 0

    public init(url: URL, channels: AVAudioChannelCount = 1) throws {
        self.url = url
        self.channels = max(1, min(channels, 2))
        self.expectedFormat = AudioSettings.pcmFormat(channels: self.channels)
        try StorageLayout.ensureDirectory(url.deletingLastPathComponent())
        // On disk Int16, handed over as Float32 like every other audio in the app.
        file = try AVAudioFile(
            forWriting: url,
            settings: AudioSettings.liveSettings(channels: self.channels),
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        stagingBuffer = AVAudioPCMBuffer(pcmFormat: self.expectedFormat, frameCapacity: 64_000)
    }

    /// Appends PCM in the shared format (1-ch or 2-ch matching `channels`).
    public func write(_ buffer: AVAudioPCMBuffer) throws {
        guard let file else { throw ChunkWriterError.closed }
        guard buffer.format == expectedFormat else { throw ChunkWriterError.unexpectedFormat }
        let incoming = buffer.frameLength
        guard incoming > 0 else { return }

        guard let staging = stagingBuffer else {
            try file.write(from: buffer)
            framesWritten += Int64(incoming)
            return
        }

        if incoming > staging.frameCapacity {
            try flush()
            try file.write(from: buffer)
            framesWritten += Int64(incoming)
            return
        }

        if stagedFrames + incoming > staging.frameCapacity {
            try flush()
        }

        guard let srcChannels = buffer.floatChannelData, let dstChannels = staging.floatChannelData else {
            try flush()
            try file.write(from: buffer)
            framesWritten += Int64(incoming)
            return
        }

        let offset = Int(stagedFrames)
        let count = Int(incoming)
        for ch in 0..<Int(channels) {
            dstChannels[ch].advanced(by: offset).update(from: srcChannels[ch], count: count)
        }
        stagedFrames += incoming
        framesWritten += Int64(incoming)

        if stagedFrames >= flushThresholdFrames {
            try flush()
        }
    }

    /// Flushes any buffered PCM frames to the underlying `AVAudioFile`.
    public func flush() throws {
        guard stagedFrames > 0 else { return }
        guard let file, let staging = stagingBuffer else {
            stagedFrames = 0
            return
        }
        staging.frameLength = stagedFrames
        do {
            try file.write(from: staging)
            stagedFrames = 0
        } catch {
            stagedFrames = 0
            throw error
        }
    }

    /// Flushes buffered frames, closes the file and returns its size in bytes.
    public func close() -> Int64 {
        try? flush()
        file = nil
        return Self.size(of: url)
    }

    public static func size(of url: URL) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }
}

/// Turns a finished live PCM chunk into the compressed file that is kept.
public enum ChunkTranscoder {
    public enum Failure: Error, LocalizedError {
        case cannotCompress(String)

        public var errorDescription: String? {
            switch self {
            case .cannotCompress(let reason): return "无法压缩录音块：\(reason)"
            }
        }
    }

    private static let framesPerBuffer: AVAudioFrameCount = 16384

    /// The compressed twin of a live chunk file: `130716.pcm.caf` → `130716.caf`.
    public static func compressedURL(for liveURL: URL) -> URL {
        liveURL.deletingPathExtension().deletingPathExtension().appendingPathExtension(AudioSettings.fileExtension)
    }

    /// Compresses `liveURL` into its twin, replacing the twin atomically once complete.
    @discardableResult
    public static func compress(liveURL: URL) throws -> URL {
        let target = compressedURL(for: liveURL)
        let temporary = target.appendingPathExtension("part")
        try? FileManager.default.removeItem(at: temporary)
        do {
            try write(liveURL, to: temporary)
            if FileManager.default.fileExists(atPath: target.path) {
                _ = try FileManager.default.replaceItemAt(target, withItemAt: temporary)
            } else {
                try FileManager.default.moveItem(at: temporary, to: target)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw Failure.cannotCompress("\(liveURL.lastPathComponent)：\(error.localizedDescription)")
        }
        return target
    }

    public struct Recovery: Sendable {
        /// Live files that were compressed just now.
        public var compressed: [URL] = []
        /// Live files that could not be compressed and are still waiting.
        public var remaining: [URL] = []
    }

    /// Leftovers from a crash or force quit. A live file whose twin was finished just needs
    /// removing; the others are compressed first, so nothing that was written is lost.
    public static func recover(in directory: URL) -> Recovery {
        var recovery = Recovery()
        let contents = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for leftover in contents where leftover.pathExtension == "part" {
            try? FileManager.default.removeItem(at: leftover)
        }
        let liveSuffix = ".\(AudioSettings.liveFileExtension)"
        let liveFiles = contents.filter { $0.lastPathComponent.hasSuffix(liveSuffix) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        for live in liveFiles {
            let target = compressedURL(for: live)
            do {
                if FileManager.default.fileExists(atPath: target.path) {
                    try FileManager.default.removeItem(at: live)
                } else {
                    try compress(liveURL: live)
                    try FileManager.default.removeItem(at: live)
                    recovery.compressed.append(target)
                }
            } catch {
                // The live file stays for the next attempt.
                recovery.remaining.append(live)
            }
        }
        return recovery
    }

    private static func write(_ liveURL: URL, to target: URL) throws {
        let input = try AVAudioFile(forReading: liveURL)
        let channels = input.processingFormat.channelCount
        let output = try AVAudioFile(
            forWriting: target,
            settings: AudioSettings.encoderSettings(channels: channels),
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        guard let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: framesPerBuffer) else {
            throw Failure.cannotCompress("无法分配缓冲区")
        }
        while true {
            buffer.frameLength = 0
            do {
                try input.read(into: buffer, frameCount: framesPerBuffer)
            } catch {
                break
            }
            if buffer.frameLength == 0 { break }
            try output.write(from: buffer)
        }
    }
}

public enum ChunkFile {
    /// Duration in milliseconds of an audio file, or nil when it cannot be read.
    public static func durationMS(of url: URL) -> Int64? {
        guard let file = try? AVAudioFile(forReading: url), file.processingFormat.sampleRate > 0 else { return nil }
        return file.length * 1000 / Int64(file.processingFormat.sampleRate)
    }
}

public extension ChunkRecord {
    /// The index row for a chunk the recorder just sealed.
    init(_ chunk: SealedChunk, origin: ChunkOrigin) {
        self.init(
            startMS: chunk.startMS,
            durationMS: chunk.durationMS,
            day: chunk.day,
            filePath: chunk.fileURL.path,
            byteCount: chunk.byteCount,
            deviceName: chunk.deviceName,
            droppedFrames: chunk.droppedFrames,
            origin: origin
        )
    }
}
