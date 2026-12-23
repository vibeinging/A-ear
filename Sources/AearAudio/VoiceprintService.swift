import AVFoundation
import AearCore
import FluidAudio
import Foundation
@preconcurrency import AVFAudio

/// Makes speaker voiceprints for sentences, on this Mac.
///
/// Model: CAM++ (3D-Speaker, trained on Chinese speech) converted to CoreML by FluidAudio;
/// 192-dimensional, L2-normalised, compared by cosine. Downloaded once (a few MB) into
/// `~/Library/Application Support/FluidAudio/Models`, then fully offline.
public actor VoiceprintService {
    public static let modelName = "campplus-v1"
    /// Speech shorter than this gives voiceprints too noisy to compare.
    public static let minimumSpeechMS: Int64 = 1_000
    /// Longer sentences are cut; more audio adds little and costs time.
    public static let maximumSpeechMS: Int64 = 12_000

    public enum State: Equatable, Sendable {
        case notLoaded
        case downloading
        case ready
        case failed(String)
    }

    public private(set) var state: State = .notLoaded
    private var embedder: CampPlusEmbedder?

    public init() {}

    public enum Failure: Error, LocalizedError {
        case speechTooShort

        public var errorDescription: String? {
            switch self {
            case .speechTooShort: return "录到的有效人声太短，请靠近麦克风正常朗读至少 3 秒"
            }
        }
    }

    /// Directory where FluidAudio stores the compiled CAM++ CoreML model.
    public static var modelDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FluidAudio/Models/\(Repo.campPlus.folderName)", isDirectory: true)
    }

    /// Whether the model files are already on disk (no download needed).
    public static var modelIsDownloaded: Bool {
        CampPlusModels.modelsExist(at: modelDirectory)
    }

    /// Disk space used by the local CAM++ model directory.
    public static var modelDiskBytes: Int64 {
        StorageLayout.size(ofDirectory: modelDirectory)
    }

    /// Loads the model, downloading it the first time.
    public func prepare() async throws {
        if embedder != nil {
            state = .ready
            return
        }
        state = .downloading
        do {
            embedder = try await CampPlusEmbedder.load()
            state = .ready
        } catch {
            state = .failed(error.localizedDescription)
            throw error
        }
    }

    /// Unloads the model from memory and deletes its cached CoreML files on disk.
    public func deleteModel() throws {
        embedder = nil
        state = .notLoaded
        let dir = Self.modelDirectory
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    /// Extracts 1–3 diverse 192-dim CAM++ voiceprints from a raw 16 kHz mono enrollment recording.
    public func extractEnrollmentVoiceprints(from samples: [Float]) async throws -> [(vector: [Float], speechMS: Int64)] {
        try await prepare()
        guard let embedder else { return [] }
        let rate = 16 // samples per ms at 16 kHz
        let levels = Self.levels(samples, windowMS: VoiceActivity.standard.windowMS)
        let spans = VoiceActivity.analyze(levels: levels).speech

        var voiced: [Float] = []
        for span in spans {
            let from = max(0, Int(span.startMS) * rate)
            let to = min(samples.count, Int(span.endMS) * rate)
            if to > from { voiced.append(contentsOf: samples[from..<to]) }
        }
        // Fallback for quiet microphones where energy VAD drops too much.
        if voiced.count < 1_500 * rate {
            voiced = samples
        }
        let totalMS = Int64(voiced.count / rate)
        guard totalMS >= 1_500 else { throw Failure.speechTooShort }

        // Split longer enrollment recordings into 2–3 slices so Matcher's topK has multiple samples.
        let slices: [[Float]]
        if totalMS >= 6_000 {
            let third = voiced.count / 3
            slices = [
                Array(voiced[0..<third]),
                Array(voiced[third..<(third * 2)]),
                Array(voiced[(third * 2)..<voiced.count]),
            ]
        } else if totalMS >= 3_600 {
            let half = voiced.count / 2
            slices = [Array(voiced[0..<half]), Array(voiced[half..<voiced.count])]
        } else {
            slices = [voiced]
        }

        var output: [(vector: [Float], speechMS: Int64)] = []
        for slice in slices where slice.count >= Int(Self.minimumSpeechMS) * rate {
            let capped = slice.count > Int(Self.maximumSpeechMS) * rate
                ? Array(slice.prefix(Int(Self.maximumSpeechMS) * rate))
                : slice
            let vector = try await embedder.embed(audio: capped)
            output.append((vector: vector, speechMS: Int64(capped.count / rate)))
        }
        if output.isEmpty { throw Failure.speechTooShort }
        return output
    }

    public struct Result: Sendable {
        public var segmentID: Int64
        /// nil when the sentence had too little speech.
        public var vector: [Float]?
        public var speechMS: Int64
        /// Top-quartile active speech loudness in dBFS (used to distinguish close-talk vs distant crosstalk).
        public var rmsDB: Float?

        public init(segmentID: Int64, vector: [Float]?, speechMS: Int64, rmsDB: Float? = nil) {
            self.segmentID = segmentID
            self.vector = vector
            self.speechMS = speechMS
            self.rmsDB = rmsDB
        }
    }

    /// Voiceprints for the sentences of one chunk. The chunk is decoded once; each sentence's
    /// stretch is reduced to its speech (pauses removed by `VoiceActivity`) before embedding.
    /// For dual-track stereo chunks, channel 0 (Left = "我") and channel 1 (Right = "对方")
    /// are extracted independently so remote/local voices never contaminate each other.
    public func voiceprints(chunk: ChunkRecord, segments: [SegmentRecord]) async throws -> [Result] {
        try await prepare()
        guard let embedder else { return [] }
        let channelCount = Int((try? AVAudioFile(forReading: chunk.fileURL))?.processingFormat.channelCount ?? 1)
        let rate = 16

        var monoCache: (samples: [Float], speech: [SpeechSpan])?
        var leftCache: (samples: [Float], speech: [SpeechSpan])?
        var rightCache: (samples: [Float], speech: [SpeechSpan])?

        func trackAudio(for segment: SegmentRecord) throws -> (samples: [Float], speech: [SpeechSpan]) {
            if channelCount >= 2 {
                let isLocal = segment.speakerID == "spk_self" || segment.speakerLabel == "我"
                if isLocal {
                    if let leftCache { return leftCache }
                    let s = try Self.readChannel16k(chunk.fileURL, channelIndex: 0)
                    let sp = VoiceActivity.analyze(levels: Self.levels(s, windowMS: VoiceActivity.standard.windowMS)).speech
                    let entry = (s, sp)
                    leftCache = entry
                    return entry
                } else {
                    if let rightCache { return rightCache }
                    let s = try Self.readChannel16k(chunk.fileURL, channelIndex: 1)
                    let sp = VoiceActivity.analyze(levels: Self.levels(s, windowMS: VoiceActivity.standard.windowMS)).speech
                    let entry = (s, sp)
                    rightCache = entry
                    return entry
                }
            }
            if let monoCache { return monoCache }
            let s = try Self.readChannel16k(chunk.fileURL, channelIndex: nil)
            let sp = VoiceActivity.analyze(levels: Self.levels(s, windowMS: VoiceActivity.standard.windowMS)).speech
            let entry = (s, sp)
            monoCache = entry
            return entry
        }

        var results: [Result] = []
        for segment in segments {
            let (samples, speech) = try trackAudio(for: segment)
            let startMS = max(0, segment.startMS - chunk.startMS)
            let endMS = min(Int64(samples.count / rate), max(startMS, segment.endMS - chunk.startMS))
            var voiced: [Float] = []
            var cursor = startMS
            for span in speech where span.endMS > startMS && span.startMS < endMS {
                let from = max(span.startMS, startMS), to = min(span.endMS, endMS)
                if to > from {
                    voiced.append(contentsOf: samples[Int(from) * rate..<Int(to) * rate])
                    cursor = to
                }
            }
            _ = cursor
            // When the energy finds no speech (very quiet audio), fall back to the whole sentence.
            if voiced.count < Int(Self.minimumSpeechMS) * rate, endMS - startMS >= Self.minimumSpeechMS {
                voiced = Array(samples[Int(startMS) * rate..<Int(endMS) * rate])
            }
            let speechMS = Int64(voiced.count / rate)
            let rmsDB: Float? = {
                guard !voiced.isEmpty else { return nil }
                let winLevels = Self.levels(voiced, windowMS: 20)
                guard !winLevels.isEmpty else { return nil }
                let sorted = winLevels.sorted()
                return sorted[min(sorted.count - 1, (sorted.count * 3) / 4)]
            }()
            guard speechMS >= Self.minimumSpeechMS else {
                results.append(Result(segmentID: segment.id, vector: nil, speechMS: speechMS, rmsDB: rmsDB))
                continue
            }
            if voiced.count > Int(Self.maximumSpeechMS) * rate { voiced = Array(voiced.prefix(Int(Self.maximumSpeechMS) * rate)) }
            let vector = try await embedder.embed(audio: voiced)
            results.append(Result(segmentID: segment.id, vector: vector, speechMS: speechMS, rmsDB: rmsDB))
        }
        return results
    }

    static func readMono16k(_ url: URL) throws -> [Float] {
        try readChannel16k(url, channelIndex: nil)
    }

    public static func readChannel16k(_ url: URL, channelIndex: Int? = nil) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let target = AudioSettings.pcmFormat
        let source = file.processingFormat
        guard let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(file.length)) else { return [] }
        try file.read(into: input)

        let workingBuffer: AVAudioPCMBuffer
        let workingFormat: AVAudioFormat
        if source.channelCount >= 2, let idx = channelIndex, idx >= 0, idx < Int(source.channelCount),
           let channelData = input.floatChannelData?[idx],
           let monoSourceFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: source.sampleRate, channels: 1, interleaved: false),
           let monoBuffer = AVAudioPCMBuffer(pcmFormat: monoSourceFormat, frameCapacity: input.frameLength),
           let dst = monoBuffer.floatChannelData?[0] {
            dst.update(from: channelData, count: Int(input.frameLength))
            monoBuffer.frameLength = input.frameLength
            workingBuffer = monoBuffer
            workingFormat = monoSourceFormat
        } else {
            workingBuffer = input
            workingFormat = source
        }

        if workingFormat.sampleRate == target.sampleRate, workingFormat.channelCount == 1, workingFormat.commonFormat == .pcmFormatFloat32,
           let channel = workingBuffer.floatChannelData?[0] {
            return Array(UnsafeBufferPointer(start: channel, count: Int(workingBuffer.frameLength)))
        }
        guard let converter = AVAudioConverter(from: workingFormat, to: target),
              let output = AVAudioPCMBuffer(
                pcmFormat: target,
                frameCapacity: AVAudioFrameCount(Double(workingBuffer.frameLength) * target.sampleRate / workingFormat.sampleRate) + 1024
              ) else { return [] }
        var consumed = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if consumed { status.pointee = .endOfStream; return nil }
            consumed = true
            status.pointee = .haveData
            return workingBuffer
        }
        if let error { throw error }
        guard let channel = output.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }

    static func levels(_ samples: [Float], windowMS: Int) -> [Float] {
        let window = max(1, 16 * windowMS)
        var levels: [Float] = []
        levels.reserveCapacity(samples.count / window + 1)
        var start = 0
        while start < samples.count {
            let end = min(samples.count, start + window)
            var sum: Float = 0
            for index in start..<end { sum += samples[index] * samples[index] }
            levels.append(10 * log10(max(sum / Float(end - start), 1e-12)))
            start = end
        }
        return levels
    }
}
