import AVFoundation
import CoreMedia
import Foundation
import Speech
import AearCore
@preconcurrency import AVFAudio

public enum SpeechEngineKind: String, Codable, Sendable, CaseIterable {
    case speechTranscriber
    case dictationTranscriber
    case sfSpeechRecognizer

    public var displayName: String {
        switch self {
        case .speechTranscriber: return "SpeechTranscriber"
        case .dictationTranscriber: return "DictationTranscriber"
        case .sfSpeechRecognizer: return "SFSpeechRecognizer"
        }
    }
}

public struct FileTranscription: Codable, Sendable, Equatable {
    public var engine: SpeechEngineKind
    public var localeIdentifier: String
    public var durationMS: Int64
    public var elapsedMS: Int64
    public var segments: [TranscribedSegment]
    /// The silences found in the audio; sentence breaks where the recogniser put no punctuation.
    public var pauses: [PauseSpan]
    /// Where the audio holds speech, from its energy and the system speech detector together.
    public var speech: [SpeechSpan] = []
    /// True when the energy check found nothing to recognise and the recogniser never ran.
    public var skippedRecognition = false
    /// Sentences the recogniser produced that were dropped as noise or fillers.
    public var droppedSegments = 0
    /// Raw result/run timings; only filled for diagnosis.
    public var details: [String]

    public var hasSpeech: Bool { !segments.isEmpty }

    public init(
        engine: SpeechEngineKind,
        localeIdentifier: String,
        durationMS: Int64,
        elapsedMS: Int64,
        segments: [TranscribedSegment],
        pauses: [PauseSpan],
        speech: [SpeechSpan] = [],
        skippedRecognition: Bool = false,
        droppedSegments: Int = 0,
        details: [String] = []
    ) {
        self.engine = engine
        self.localeIdentifier = localeIdentifier
        self.durationMS = durationMS
        self.elapsedMS = elapsedMS
        self.segments = segments
        self.pauses = pauses
        self.speech = speech
        self.skippedRecognition = skippedRecognition
        self.droppedSegments = droppedSegments
        self.details = details
    }
}

public enum SpeechEngineError: Error, LocalizedError, Equatable {
    case transcriberUnavailable
    case localeNotSupported(String)
    case assetsNotInstalled(String)
    case cannotOpenFile(String)
    case analysisFailed(String)
    case timedOut

    public var errorDescription: String? {
        switch self {
        case .transcriberUnavailable: return "这台 Mac 上没有可用的转写引擎"
        case .localeNotSupported(let id): return "转写引擎不支持语言 \(id)"
        case .assetsNotInstalled(let id): return "\(id) 的语言包尚未安装"
        case .cannotOpenFile(let name): return "无法读取音频文件 \(name)"
        case .analysisFailed(let reason): return "转写失败：\(reason)"
        case .timedOut: return "转写超时"
        }
    }
}

public struct LocaleSupport: Codable, Sendable, Equatable {
    public var supported: Bool
    public var installed: Bool
    public var assetStatus: String
    public var needsDownload: Bool
}

public struct SpeechStatus: Codable, Sendable, Equatable {
    public var locale: String
    public var speechTranscriberAvailable: Bool
    public var speechTranscriber: LocaleSupport
    public var dictationTranscriber: LocaleSupport
    public var sfSpeechRecognizer: LocaleSupport = LocaleSupport(supported: false, installed: false, assetStatus: "unavailable", needsDownload: false)
    public var speechTranscriberFormats: [String]
    public var dictationTranscriberFormats: [String]
    public var reservedLocales: [String]
}

/// Coordinates `SFSpeechRecognizer` usage within the process so offline chunk transcription
/// (`SFSpeechURLRecognitionRequest`) and streaming live captions (`SFSpeechAudioBufferRecognitionRequest`)
/// never contend for the single active task allowed by `localspeechrecognition`.
public actor SFSpeechRecognitionGate {
    public static let shared = SFSpeechRecognitionGate()

    private var activeBatchRuns = 0
    private var liveSessions: [UUID: @Sendable (_ suspended: Bool) -> Void] = [:]

    public var isBatchRunning: Bool { activeBatchRuns > 0 }

    public func registerLiveSession(id: UUID, onSuspendChanged: @escaping @Sendable (_ suspended: Bool) -> Void) -> Bool {
        liveSessions[id] = onSuspendChanged
        return activeBatchRuns > 0
    }

    public func unregisterLiveSession(id: UUID) {
        liveSessions.removeValue(forKey: id)
    }

    public func beginBatch() async {
        let wasIdle = (activeBatchRuns == 0)
        activeBatchRuns += 1
        if wasIdle && !liveSessions.isEmpty {
            for hook in liveSessions.values { hook(true) }
            try? await Task.sleep(nanoseconds: 180_000_000)
        }
    }

    public func endBatch() {
        activeBatchRuns = max(0, activeBatchRuns - 1)
        if activeBatchRuns == 0 && !liveSessions.isEmpty {
            for hook in liveSessions.values { hook(false) }
        }
    }

    public func withBatchPriority<T: Sendable>(_ operation: @Sendable () async throws -> T) async rethrows -> T {
        await beginBatch()
        do {
            let result = try await operation()
            endBatch()
            return result
        } catch {
            endBatch()
            throw error
        }
    }
}

@available(macOS 26.0, *)
private actor ModernAssetHealer {
    static let shared = ModernAssetHealer()

    private var lastAttemptByLocale: [String: Date] = [:]
    private let cooldownSeconds: TimeInterval = 600

    func healIfDue(locale: Locale) async {
        let now = Date()
        if let last = lastAttemptByLocale[locale.identifier], now.timeIntervalSince(last) < cooldownSeconds {
            return
        }
        lastAttemptByLocale[locale.identifier] = now
        try? await SpeechEngine.installAssets(for: locale)
    }
}

/// Transcribes finished chunk files with the system speech models. One call = one fresh
/// analyzer, so a stuck recognition cannot poison the next chunk.
///
/// Per chunk: the file is opened once, its energy is scanned (fast, vDSP) to find speech and
/// pauses; a chunk with nothing above its background never reaches the recogniser. Every
/// sentence the recogniser returns has to sit on detected speech and be confident enough,
/// which removes the 「嗯」「啊」 a recogniser makes up from fan noise or a quiet room.
public struct SpeechEngine: Sendable {
    /// How the audio reaches the analyzer. `auto` is what the app uses; the rest exist for diagnosis.
    public enum InputMode: String, Sendable {
        case auto, int16File, floatFile, convertedBuffers
    }

    public enum DetectorSensitivity: String, Codable, Sendable {
        case low, medium, high
    }

    public var locale: Locale
    /// nil picks SpeechTranscriber and falls back to DictationTranscriber / SFSpeechRecognizer.
    public var kind: SpeechEngineKind?
    public var timeoutSeconds: Double
    public var inputMode: InputMode = .auto
    /// Collect raw timings in `FileTranscription.details`.
    public var verbose = false
    /// Skip the recogniser for chunks whose energy shows nothing but background.
    public var skipsSilentChunks = true
    /// Run the system speech detector next to the recogniser; nil leaves it out. Off by default:
    /// on macOS 26.5 it reports as installed but delivers no results when fed a file, so the
    /// energy analysis decides alone. `aearctl transcribe --detector low` tries it again.
    public var detectorSensitivity: DetectorSensitivity? = nil
    /// Drop sentences that do not sit on speech or that the recogniser is unsure of.
    public var filtersNoise = true
    /// Use on-device CoreML Silero VAD (via FluidAudio) to distinguish human voice from
    /// keyboard clicks, knocks, and ambient noise. Falls back to energy VAD if unavailable.
    public var useNeuralVAD = true
    public var voiceActivity: VoiceActivity.Settings = .standard
    public var gate: SpeechGate.Settings = .standard

    public init(locale: Locale = Locale(identifier: "zh-CN"), kind: SpeechEngineKind? = nil, timeoutSeconds: Double = 900) {
        self.locale = locale
        self.kind = kind
        self.timeoutSeconds = timeoutSeconds
    }

    /// Resolves an `SFSpeechRecognizer` matching `locale` (used on macOS 14–15 and Intel Macs).
    public static func makeSFSpeechRecognizer(for locale: Locale) -> SFSpeechRecognizer? {
        if let direct = SFSpeechRecognizer(locale: locale) {
            return direct
        }
        let supported = SFSpeechRecognizer.supportedLocales()
        let targetLang = locale.language.languageCode?.identifier.lowercased()
        let targetRegion = locale.region?.identifier.lowercased()
        if let targetLang, let targetRegion,
           let exact = supported.first(where: {
               $0.language.languageCode?.identifier.lowercased() == targetLang
               && $0.region?.identifier.lowercased() == targetRegion
           }),
           let rec = SFSpeechRecognizer(locale: exact) {
            return rec
        }
        if let targetLang,
           let fallback = supported.first(where: { $0.language.languageCode?.identifier.lowercased() == targetLang }),
           let rec = SFSpeechRecognizer(locale: fallback) {
            return rec
        }
        return nil
    }

    public static func status(for locale: Locale) async -> SpeechStatus {
        var speech = LocaleSupport(supported: false, installed: false, assetStatus: "unavailable", needsDownload: false)
        var dictation = speech
        var sfSpeech = speech
        var speechFormats: [String] = []
        var dictationFormats: [String] = []
        var speechAvailable = false
        var reserved: [String] = []

        if let recognizer = makeSFSpeechRecognizer(for: locale) {
            sfSpeech.supported = true
            sfSpeech.installed = true
            sfSpeech.assetStatus = recognizer.supportsOnDeviceRecognition ? "installed (on-device)" : "installed"
            sfSpeech.needsDownload = false
        }

        if #available(macOS 26.0, *) {
            speechAvailable = SpeechTranscriber.isAvailable
            if let module = await speechModule(locale) {
                speech.supported = true
                speech.assetStatus = name(of: await AssetInventory.status(forModules: [module]))
                speech.installed = speech.assetStatus == "installed"
                speech.needsDownload = await installationPending(module)
                let formats = await module.availableCompatibleAudioFormats
                speechFormats = describe(formats)
            }
            if let module = await dictationModule(locale) {
                dictation.supported = true
                dictation.assetStatus = name(of: await AssetInventory.status(forModules: [module]))
                dictation.installed = dictation.assetStatus == "installed"
                dictation.needsDownload = await installationPending(module)
                let formats = await module.availableCompatibleAudioFormats
                dictationFormats = describe(formats)
            }
            reserved = await AssetInventory.reservedLocales.map(\.identifier)
        }

        return SpeechStatus(
            locale: locale.identifier,
            speechTranscriberAvailable: speechAvailable,
            speechTranscriber: speech,
            dictationTranscriber: dictation,
            sfSpeechRecognizer: sfSpeech,
            speechTranscriberFormats: speechFormats,
            dictationTranscriberFormats: dictationFormats,
            reservedLocales: reserved
        )
    }

    /// Downloads and installs the on-device models for `locale`, reporting progress 0…1.
    public static func installAssets(for locale: Locale, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        if #available(macOS 26.0, *) {
            var modules: [any SpeechModule] = []
            if let speech = await speechModule(locale) {
                modules.append(speech)
            }
            if let dictation = await dictationModule(locale) {
                modules.append(dictation)
            }
            if !modules.isEmpty {
                _ = try? await AssetInventory.reserve(locale: locale)
                if let equivalent = await SpeechTranscriber.supportedLocale(equivalentTo: locale), equivalent != locale {
                    _ = try? await AssetInventory.reserve(locale: equivalent)
                }
                if let request = try await AssetInventory.assetInstallationRequest(supporting: modules) {
                    let observation = request.progress.observe(\.fractionCompleted, options: [.new]) { p, _ in
                        progress?(p.fractionCompleted)
                    }
                    defer { observation.invalidate() }
                    try await request.downloadAndInstall()
                }
                progress?(1.0)
                return
            }
        }
        if makeSFSpeechRecognizer(for: locale) != nil {
            progress?(1.0)
            return
        }
        throw SpeechEngineError.localeNotSupported(locale.identifier)
    }

    public func transcribe(fileURL: URL) async throws -> FileTranscription {
        if let probe = try? AVAudioFile(forReading: fileURL), probe.processingFormat.channelCount >= 2 {
            return try await transcribeDualTrack(fileURL: fileURL)
        }
        return try await transcribeSingleChannel(fileURL: fileURL)
    }

    /// Dual-track meeting transcription: splits stereo Left (local mic = "我") and Right (system
    /// playback = "对方") into two independent mono tracks, runs Silero VAD + SpeechTranscriber on
    /// each so overlapping speech never collides, and merges chronologically.
    private func transcribeDualTrack(fileURL: URL) async throws -> FileTranscription {
        let startedAt = Date()
        let (leftURL, rightURL, durationMS) = try Self.splitStereoTracks(fileURL: fileURL)
        defer {
            try? FileManager.default.removeItem(at: leftURL)
            try? FileManager.default.removeItem(at: rightURL)
        }

        let leftResult = try await transcribeSingleChannel(fileURL: leftURL)
        let rightResult = try await transcribeSingleChannel(fileURL: rightURL)

        let leftRMS = Self.segmentRMSLevelsDB(fileURL: leftURL, segments: leftResult.segments)
        let filteredLeft = Self.filterDualTrackLeftChannel(
            left: leftResult.segments,
            right: rightResult.segments,
            leftRMSDB: leftRMS
        )

        var merged: [TranscribedSegment] = []
        for var seg in filteredLeft.kept {
            seg.speakerID = "spk_self"
            seg.speakerLabel = "我"
            seg.speakerSource = .auto
            merged.append(seg)
        }
        for var seg in rightResult.segments {
            seg.speakerLabel = "对方"
            seg.speakerSource = .auto
            merged.append(seg)
        }
        merged.sort { ($0.startMS, $0.endMS) < ($1.startMS, $1.endMS) }

        var details: [String] = []
        if verbose {
            details.append(
                "双轨分声道转写：左轨(我) \(filteredLeft.kept.count)/\(leftResult.segments.count) 句"
                + "（剔除外放回声 \(filteredLeft.droppedEchoCount) 句、远场微弱串音 \(filteredLeft.droppedDistantCount) 句），"
                + "右轨(对方) \(rightResult.segments.count) 句"
            )
            details.append(contentsOf: leftResult.details.map { "[左/我] \($0)" })
            details.append(contentsOf: rightResult.details.map { "[右/对方] \($0)" })
        }

        return FileTranscription(
            engine: leftResult.engine,
            localeIdentifier: locale.identifier,
            durationMS: durationMS,
            elapsedMS: Int64(Date().timeIntervalSince(startedAt) * 1000),
            segments: merged,
            pauses: (leftResult.pauses + rightResult.pauses).sorted { $0.startMS < $1.startMS },
            speech: (leftResult.speech + rightResult.speech).sorted { $0.startMS < $1.startMS },
            skippedRecognition: leftResult.skippedRecognition && rightResult.skippedRecognition,
            droppedSegments: leftResult.droppedSegments
                + rightResult.droppedSegments
                + filteredLeft.droppedEchoCount
                + filteredLeft.droppedDistantCount,
            details: details
        )
    }

    /// Removes two classes of unwanted microphone bleed on the Left ("我") channel of dual-track calls:
    /// 1. Acoustic speakerphone echo: utterances played out of speakers on the Right ("对方") channel
    ///    and re-captured by an open mic (e.g. `MN108` speakerphone or MacBook speakers).
    /// 2. Extreme distant room murmurs (>= 20 dB below confirmed close-talk speech in the same chunk
    ///    and below -42 dBFS).
    public static func filterDualTrackLeftChannel(
        left: [TranscribedSegment],
        right: [TranscribedSegment],
        leftRMSDB: [Float?] = []
    ) -> (kept: [TranscribedSegment], droppedEchoCount: Int, droppedDistantCount: Int) {
        guard !left.isEmpty else { return ([], 0, 0) }

        let preparedRight: [(seg: TranscribedSegment, spoken: String, chars: [Character])] = right.compactMap { seg in
            let s = TranscriptText.spokenText(seg.text).lowercased()
            guard !s.isEmpty else { return nil }
            return (seg, s, Array(s))
        }

        // Compute close-talk reference peak from non-trivial Left utterances before echo pruning.
        let validRMS = leftRMSDB.compactMap { $0 }.filter { $0 > -95 }
        let maxLeftRMS = validRMS.max()

        var afterEcho: [(seg: TranscribedSegment, rms: Float?)] = []
        var droppedEcho = 0

        for (idx, lSeg) in left.enumerated() {
            let rms: Float? = idx < leftRMSDB.count ? leftRMSDB[idx] : nil
            let lSpoken = TranscriptText.spokenText(lSeg.text).lowercased()
            let lChars = Array(lSpoken)
            guard !lChars.isEmpty else {
                afterEcho.append((lSeg, rms))
                continue
            }

            var isEcho = false
            if !preparedRight.isEmpty {
                // Speakerphone echo arrives in the mic concurrently or slightly delayed (up to ~850 ms)
                // relative to the digital system stream.
                let overlappingRight = preparedRight.filter { r in
                    lSeg.startMS <= r.seg.endMS + 850 && lSeg.endMS >= r.seg.startMS - 250
                }

                if !overlappingRight.isEmpty {
                    if lChars.count >= 4 {
                        let combinedRightChars = overlappingRight.flatMap(\.chars)
                        let lcs = dualTrackLCS(lChars, combinedRightChars)
                        let containment = Double(lcs) / Double(lChars.count)
                        let bigram = dualTrackBigramContainment(shorter: lChars, longer: combinedRightChars)
                        if (containment >= 0.72 && bigram >= 0.35) || containment >= 0.85 {
                            isEcho = true
                        }
                    } else if lChars.count == 3 {
                        isEcho = overlappingRight.contains { r in
                            lSeg.startMS >= r.seg.startMS - 150
                                && lSeg.startMS <= r.seg.endMS + 650
                                && (r.spoken == lSpoken || (r.chars.count <= 9 && r.spoken.contains(lSpoken)))
                        }
                    } else if lChars.count == 2 {
                        let quietRelativeToPeak: Bool = {
                            guard let rms, let peak = maxLeftRMS, peak >= -26 else { return true }
                            return rms <= peak - 4.5
                        }()
                        if quietRelativeToPeak {
                            isEcho = overlappingRight.contains { r in
                                lSeg.startMS >= r.seg.startMS - 100
                                    && lSeg.startMS <= r.seg.startMS + 650
                                    && r.spoken == lSpoken
                            }
                        }
                    }
                }
            }

            if isEcho {
                droppedEcho += 1
            } else {
                afterEcho.append((lSeg, rms))
            }
        }

        // Distant faint background murmur gate (only engages when confirmed near-field speech >= -30 dBFS exists).
        let nearFieldPeak = afterEcho.compactMap(\.rms).filter { $0 >= -30.0 }.max()
        var kept: [TranscribedSegment] = []
        var droppedDistant = 0
        for item in afterEcho {
            if let peak = nearFieldPeak, let rms = item.rms,
               rms <= peak - 20.0, rms < -42.0 {
                droppedDistant += 1
            } else {
                kept.append(item.seg)
            }
        }
        return (kept, droppedEcho, droppedDistant)
    }

    private static func segmentRMSLevelsDB(fileURL: URL, segments: [TranscribedSegment]) -> [Float?] {
        guard !segments.isEmpty,
              let samples = try? VoiceprintService.readChannel16k(fileURL, channelIndex: nil),
              !samples.isEmpty else {
            return Array(repeating: nil, count: segments.count)
        }
        let rate = 16 // samples per ms at 16 kHz
        return segments.map { seg in
            let from = max(0, min(samples.count, Int(seg.startMS) * rate))
            let to = max(from, min(samples.count, Int(seg.endMS) * rate))
            guard to - from >= 160 else { return nil }
            let levels = VoiceprintService.levels(Array(samples[from..<to]), windowMS: 20)
            guard !levels.isEmpty else { return nil }
            // Top-quartile active speech window RMS avoids penalizing pauses inside a sentence.
            let sorted = levels.sorted()
            let q75Index = min(sorted.count - 1, (sorted.count * 3) / 4)
            return sorted[q75Index]
        }
    }

    private static func dualTrackBigramContainment(shorter: [Character], longer: [Character]) -> Double {
        guard shorter.count >= 2, longer.count >= 2 else { return 0 }
        var counts: [String: Int] = [:]
        counts.reserveCapacity(longer.count - 1)
        for i in 0..<(longer.count - 1) {
            let key = String([longer[i], longer[i + 1]])
            counts[key, default: 0] += 1
        }
        var hit = 0
        for i in 0..<(shorter.count - 1) {
            let key = String([shorter[i], shorter[i + 1]])
            if let rem = counts[key], rem > 0 {
                hit += 1
                counts[key] = rem - 1
            }
        }
        return Double(hit) / Double(shorter.count - 1)
    }

    private static func dualTrackLCS(_ a: [Character], _ b: [Character]) -> Int {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        let (rows, cols) = a.count >= b.count ? (a, b) : (b, a)
        var prev = [Int](repeating: 0, count: cols.count + 1)
        var curr = [Int](repeating: 0, count: cols.count + 1)
        for chA in rows {
            for (j, chB) in cols.enumerated() {
                if chA == chB {
                    curr[j + 1] = prev[j] + 1
                } else {
                    curr[j + 1] = max(prev[j + 1], curr[j])
                }
            }
            swap(&prev, &curr)
            for k in curr.indices { curr[k] = 0 }
        }
        return prev[cols.count]
    }

    /// Splits a 2-channel stereo audio file into two temporary mono Float32 `.caf` files.
    public static func splitStereoTracks(fileURL: URL) throws -> (left: URL, right: URL, durationMS: Int64) {
        let input: AVAudioFile
        do {
            input = try AVAudioFile(forReading: fileURL)
        } catch {
            throw SpeechEngineError.cannotOpenFile("\(fileURL.lastPathComponent)：\(error)")
        }
        let sampleRate = input.processingFormat.sampleRate
        let durationMS = Int64(Double(input.length) / max(sampleRate, 1) * 1000)

        let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let monoSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let token = UUID().uuidString.prefix(8)
        let leftURL = FileManager.default.temporaryDirectory.appendingPathComponent("aear-left-\(token).caf")
        let rightURL = FileManager.default.temporaryDirectory.appendingPathComponent("aear-right-\(token).caf")

        let leftFile = try AVAudioFile(forWriting: leftURL, settings: monoSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let rightFile = try AVAudioFile(forWriting: rightURL, settings: monoSettings, commonFormat: .pcmFormatFloat32, interleaved: false)

        let batch: AVAudioFrameCount = 16384
        guard let stereoBuf = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: batch),
              let leftBuf = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: batch),
              let rightBuf = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: batch),
              let leftDst = leftBuf.floatChannelData?[0],
              let rightDst = rightBuf.floatChannelData?[0] else {
            throw SpeechEngineError.analysisFailed("无法分配双轨拆轨缓冲")
        }

        while true {
            stereoBuf.frameLength = 0
            do {
                try input.read(into: stereoBuf, frameCount: batch)
            } catch {
                break
            }
            let n = Int(stereoBuf.frameLength)
            if n == 0 { break }
            guard let channels = stereoBuf.floatChannelData else { break }
            leftDst.update(from: channels[0], count: n)
            rightDst.update(from: channels[1], count: n)
            leftBuf.frameLength = AVAudioFrameCount(n)
            rightBuf.frameLength = AVAudioFrameCount(n)
            try leftFile.write(from: leftBuf)
            try rightFile.write(from: rightBuf)
        }
        return (leftURL, rightURL, durationMS)
    }

    private func transcribeSingleChannel(fileURL: URL) async throws -> FileTranscription {
        let startedAt = Date()
        let audioFile: AVAudioFile
        do {
            switch inputMode {
            case .auto, .floatFile, .convertedBuffers:
                // The analyzer takes the file's own Float32 decoding at every sample rate seen so far,
                // even though `availableCompatibleAudioFormats` only lists Int16.
                audioFile = try AVAudioFile(forReading: fileURL)
            case .int16File:
                audioFile = try AVAudioFile(forReading: fileURL, commonFormat: .pcmFormatInt16, interleaved: false)
            }
        } catch {
            throw SpeechEngineError.cannotOpenFile("\(fileURL.lastPathComponent)：\(error)")
        }
        let durationMS = Int64(Double(audioFile.length) / audioFile.processingFormat.sampleRate * 1000)

        // One pass over the samples; the file's position is back at the start afterwards, so the
        // analyzer reads the same handle instead of opening and decoding the file a second time.
        let scanStarted = Date()
        let activity = SilenceScanner.activity(in: audioFile, settings: voiceActivity)
        let scanMS = Int64(Date().timeIntervalSince(scanStarted) * 1000)
        var details: [String] = []
        if verbose {
            details.append(String(format: "能量扫描 %d ms：底噪 %.1f dBFS，语音 %.1f dBFS，语音段 %d 个共 %.1f 秒，停顿 %d 个",
                                  scanMS, activity.floorDB, activity.speechDB, activity.speech.count,
                                  Double(activity.speechMS) / 1000, activity.pauses.count))
        }

        let reportEngine = await defaultReportEngine()
        if skipsSilentChunks, !activity.hasCandidateSpeech {
            if verbose { details.append("没有高出底噪的声音，未调用识别器") }
            return FileTranscription(
                engine: reportEngine, localeIdentifier: locale.identifier, durationMS: durationMS,
                elapsedMS: Int64(Date().timeIntervalSince(startedAt) * 1000), segments: [], pauses: [],
                speech: [], skippedRecognition: true, details: details
            )
        }

        var neuralSpeech: [SpeechSpan]?
        if useNeuralVAD {
            let vadStarted = Date()
            neuralSpeech = await NeuralVAD.shared.speechSpans(in: fileURL)
            let vadMS = Int64(Date().timeIntervalSince(vadStarted) * 1000)
            if let spans = neuralSpeech {
                if verbose {
                    let totalSec = Double(spans.reduce(Int64(0)) { $0 + $1.durationMS }) / 1000
                    details.append(String(format: "Silero VAD %d ms：人声段 %d 个共 %.1f 秒", vadMS, spans.count, totalSec))
                }
                if skipsSilentChunks, spans.isEmpty {
                    if verbose { details.append("Silero VAD 未检测到人声（环境声/敲击），跳过识别器") }
                    return FileTranscription(
                        engine: reportEngine, localeIdentifier: locale.identifier, durationMS: durationMS,
                        elapsedMS: Int64(Date().timeIntervalSince(startedAt) * 1000), segments: [], pauses: [],
                        speech: [], skippedRecognition: true, details: details
                    )
                }
            }
        }

        if kind == .sfSpeechRecognizer {
            return try await transcribeWithSFSpeech(
                fileURL: fileURL, audioFile: audioFile, durationMS: durationMS,
                activity: activity, neuralSpeech: neuralSpeech, startedAt: startedAt, details: details
            )
        }

        if #available(macOS 26.0, *) {
            do {
                let (engine, module) = try await resolvedModuleWithAutoHeal()
                let compatible = await module.availableCompatibleAudioFormats
                // Only the diagnosis mode converts; normal operation feeds the file directly.
                let convert = inputMode == .convertedBuffers
                let target = Self.preferredFormat(in: compatible, sampleRate: audioFile.processingFormat.sampleRate).flatMap {
                    AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: $0.sampleRate, channels: 1, interleaved: false)
                }

                let run = try await recognize(module, audioFile: audioFile, convert: convert, target: target, details: &details)
                var transcription = finish(run, engine: engine, durationMS: durationMS, activity: activity, neuralSpeech: neuralSpeech, details: details)
                transcription.elapsedMS = Int64(Date().timeIntervalSince(startedAt) * 1000)
                return transcription
            } catch {
                // If Apple's in-process SpeechFramework XPC singleton became stale after sleep
                // (e.g. NSCocoaErrorDomain Code=4099), retry once in a fresh short-lived worker
                // process before degrading to SFSpeechRecognizer.
                if let recovered = try? await transcribeViaWorkerSubprocess(fileURL: fileURL) {
                    return recovered
                }
                // On Intel Macs or systems without AssetInventory models installed, fall back automatically
                // to SFSpeechRecognizer when the caller did not pin a modern engine.
                if kind == nil, Self.makeSFSpeechRecognizer(for: locale) != nil {
                    if verbose { details.append("SpeechAnalyzer 不可用（\(error.localizedDescription)），回退 SFSpeechRecognizer") }
                    return try await transcribeWithSFSpeech(
                        fileURL: fileURL, audioFile: audioFile, durationMS: durationMS,
                        activity: activity, neuralSpeech: neuralSpeech, startedAt: startedAt, details: details
                    )
                }
                throw error
            }
        }

        if kind == .speechTranscriber || kind == .dictationTranscriber {
            throw SpeechEngineError.transcriberUnavailable
        }
        return try await transcribeWithSFSpeech(
            fileURL: fileURL, audioFile: audioFile, durationMS: durationMS,
            activity: activity, neuralSpeech: neuralSpeech, startedAt: startedAt, details: details
        )
    }

    private func defaultReportEngine() async -> SpeechEngineKind {
        if let kind { return kind }
        if #available(macOS 26.0, *) {
            if let (engine, _) = try? await resolvedModule() {
                return engine
            }
        }
        return .sfSpeechRecognizer
    }

    // MARK: - SFSpeechRecognizer Fallback (macOS 14–15 & Intel x86_64)

    /// Transcribes a mono audio file with `SFSpeechRecognizer`, slicing speech windows to <=45s
    /// so long 5-minute chunks never hit Apple's ~60s recognition limit.
    private func transcribeWithSFSpeech(
        fileURL: URL,
        audioFile: AVAudioFile,
        durationMS: Int64,
        activity: ActivityReport,
        neuralSpeech: [SpeechSpan]?,
        startedAt: Date,
        details initial: [String]
    ) async throws -> FileTranscription {
        guard let recognizer = Self.makeSFSpeechRecognizer(for: locale) else {
            throw SpeechEngineError.localeNotSupported(locale.identifier)
        }
        var details = initial
        let baseSpeech = neuralSpeech ?? activity.speech
        let windows = Self.buildSFSpeechWindows(
            speech: baseSpeech,
            pauses: activity.pauses,
            durationMS: durationMS,
            skipsSilent: skipsSilentChunks
        )
        if verbose {
            details.append("SFSpeechRecognizer（onDevice=\(recognizer.supportsOnDeviceRecognition)）：共 \(windows.count) 个分段窗口")
        }

        var candidates: [SpeechGate.Candidate] = []
        var seen: Set<TranscribedSegment> = []
        var windowsAttempted = 0
        var noSpeechErrorWindows = 0

        await SFSpeechRecognitionGate.shared.beginBatch()
        do {
            for window in windows {
                let directFile = windows.count == 1 && window.startMS == 0 && window.endMS >= durationMS - 500 && durationMS <= 48_000
                let targetURL: URL
                var tempURL: URL?
                if directFile {
                    targetURL = fileURL
                } else {
                    guard let sliced = try Self.writeSlice(from: audioFile, startMS: window.startMS, endMS: window.endMS) else {
                        continue
                    }
                    targetURL = sliced
                    tempURL = sliced
                }
                defer {
                    if let tempURL { try? FileManager.default.removeItem(at: tempURL) }
                }

                windowsAttempted += 1
                let offsetMS: Int64 = directFile ? 0 : window.startMS
                let sliceResult = try await recognizeSFSpeechSlice(
                    recognizer: recognizer,
                    url: targetURL,
                    offsetMS: offsetMS,
                    details: &details
                )
                if sliceResult.pieces.isEmpty {
                    if sliceResult.hitNoSpeechError {
                        noSpeechErrorWindows += 1
                    }
                    continue
                }

                let windowEndMS = max(window.endMS, sliceResult.pieces.last?.endMS ?? window.endMS)
                let inside = activity.pauses.filter { $0.endMS > window.startMS && $0.startMS < windowEndMS }
                for segment in TranscriptText.sentences(from: sliceResult.pieces, endMS: windowEndMS, pauses: inside) {
                    guard seen.insert(segment).inserted else { continue }
                    let own = sliceResult.confidences.filter { $0.startMS >= segment.startMS && $0.startMS < segment.endMS }.map(\.value)
                    let mean = own.isEmpty ? nil : own.reduce(0, +) / Double(own.count)
                    candidates.append(SpeechGate.Candidate(segment: segment, confidence: mean))
                }
            }
            await SFSpeechRecognitionGate.shared.endBatch()
        } catch {
            await SFSpeechRecognitionGate.shared.endBatch()
            if let recovered = try? await transcribeViaWorkerSubprocess(fileURL: fileURL) {
                return recovered
            }
            throw error
        }

        let totalSpeechMS = baseSpeech.reduce(Int64(0)) { $0 + $1.durationMS }
        if candidates.isEmpty && windowsAttempted > 0 && noSpeechErrorWindows == windowsAttempted && totalSpeechMS >= 8_000 {
            if let recovered = try? await transcribeViaWorkerSubprocess(fileURL: fileURL) {
                return recovered
            }
            throw SpeechEngineError.analysisFailed("系统语音识别服务繁忙（1110），稍后将自动重试")
        }

        var segments: [TranscribedSegment] = []
        var dropped = 0
        for candidate in candidates {
            if !filtersNoise || SpeechGate.keep(candidate, speech: baseSpeech, settings: gate) {
                segments.append(candidate.segment)
            } else {
                dropped += 1
                if verbose {
                    let confidence = candidate.confidence.map { String(format: "%.2f", $0) } ?? "无"
                    let overlap = VoiceActivity.overlapMS(baseSpeech, start: candidate.segment.startMS, end: candidate.segment.endMS)
                    details.append("丢弃 [\(candidate.segment.startMS)–\(candidate.segment.endMS)] 置信度 \(confidence) 语音重叠 \(overlap) ms：\(candidate.segment.text)")
                }
            }
        }
        segments.sort { $0.startMS < $1.startMS }

        return FileTranscription(
            engine: .sfSpeechRecognizer,
            localeIdentifier: locale.identifier,
            durationMS: durationMS,
            elapsedMS: Int64(Date().timeIntervalSince(startedAt) * 1000),
            segments: segments,
            pauses: activity.pauses,
            speech: baseSpeech,
            skippedRecognition: false,
            droppedSegments: dropped,
            details: details
        )
    }

    private struct SFSpeechSliceResult {
        var pieces: [TimedPiece]
        var confidences: [(startMS: Int64, value: Double)]
        var hitNoSpeechError: Bool = false
    }

    private func recognizeSFSpeechSlice(
        recognizer: SFSpeechRecognizer,
        url: URL,
        offsetMS: Int64,
        details: inout [String]
    ) async throws -> SFSpeechSliceResult {
        let preferOnDevice = recognizer.supportsOnDeviceRecognition
        do {
            return try await runOneSFSpeechRequest(
                recognizer: recognizer,
                url: url,
                offsetMS: offsetMS,
                requiresOnDevice: preferOnDevice
            )
        } catch {
            if Self.isSFSpeechNoSpeechError(error) {
                return SFSpeechSliceResult(pieces: [], confidences: [], hitNoSpeechError: true)
            }
            if preferOnDevice {
                if verbose {
                    details.append("SFSpeech 离线识别失败（\(error.localizedDescription)），回退系统服务识别")
                }
                do {
                    return try await runOneSFSpeechRequest(
                        recognizer: recognizer,
                        url: url,
                        offsetMS: offsetMS,
                        requiresOnDevice: false
                    )
                } catch {
                    if Self.isSFSpeechNoSpeechError(error) {
                        return SFSpeechSliceResult(pieces: [], confidences: [], hitNoSpeechError: true)
                    }
                    throw SpeechEngineError.analysisFailed(error.localizedDescription)
                }
            }
            throw SpeechEngineError.analysisFailed(error.localizedDescription)
        }
    }

    private func runOneSFSpeechRequest(
        recognizer: SFSpeechRecognizer,
        url: URL,
        offsetMS: Int64,
        requiresOnDevice: Bool
    ) async throws -> SFSpeechSliceResult {
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        request.requiresOnDeviceRecognition = requiresOnDevice

        let windowTimeout = min(max(timeoutSeconds, 15), 75)

        return try await withCheckedThrowingContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            var taskRef: SFSpeechRecognitionTask?
            var timeoutTask: Task<Void, Never>?

            func finish(_ result: Result<SFSpeechSliceResult, Error>) {
                lock.lock()
                guard !resumed else {
                    lock.unlock()
                    return
                }
                resumed = true
                let t = timeoutTask
                timeoutTask = nil
                let recTask = taskRef
                taskRef = nil
                lock.unlock()
                t?.cancel()
                if case .failure = result {
                    recTask?.cancel()
                }
                continuation.resume(with: result)
            }

            let recognitionTask = recognizer.recognitionTask(with: request) { result, error in
                if let error {
                    finish(.failure(error))
                    return
                }
                guard let result, result.isFinal else { return }
                let parsed = Self.extractSFSpeechPieces(from: result.bestTranscription, offsetMS: offsetMS)
                finish(.success(parsed))
            }

            lock.lock()
            if resumed {
                lock.unlock()
                recognitionTask.cancel()
                return
            }
            taskRef = recognitionTask
            timeoutTask = Task {
                try? await Task.sleep(nanoseconds: UInt64(windowTimeout * 1_000_000_000))
                finish(.failure(SpeechEngineError.timedOut))
            }
            lock.unlock()
        }
    }

    private static func isSFSpeechNoSpeechError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == "kAFAssistantErrorDomain", ns.code == 1110 {
            return true
        }
        return ns.localizedDescription.lowercased().contains("no speech detected")
    }

    private static func extractSFSpeechPieces(from transcription: SFTranscription, offsetMS: Int64) -> SFSpeechSliceResult {
        let formatted = transcription.formattedString
        let nsFormatted = formatted as NSString
        let segments = transcription.segments
        guard !segments.isEmpty else {
            let trimmed = formatted.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return SFSpeechSliceResult(pieces: [], confidences: []) }
            return SFSpeechSliceResult(pieces: [TimedPiece(text: trimmed, startMS: offsetMS, endMS: offsetMS + 500)], confidences: [])
        }

        var pieces: [TimedPiece] = []
        var confidences: [(startMS: Int64, value: Double)] = []
        let totalLen = nsFormatted.length

        for idx in 0..<segments.count {
            let seg = segments[idx]
            let segStart = max(0, offsetMS + Int64((seg.timestamp * 1000).rounded()))
            let durMS = max(Int64((seg.duration * 1000).rounded()), 1)
            let segEnd = segStart + durMS

            // Include any trailing punctuation between this segment and the next segment from `formattedString`.
            var text = seg.substring
            let range = seg.substringRange
            if range.location != NSNotFound, range.location >= 0, range.location + range.length <= totalLen {
                let startLoc = idx == 0 ? 0 : range.location
                let endLoc: Int
                if idx + 1 < segments.count,
                   segments[idx + 1].substringRange.location != NSNotFound,
                   segments[idx + 1].substringRange.location >= range.location + range.length,
                   segments[idx + 1].substringRange.location <= totalLen {
                    endLoc = segments[idx + 1].substringRange.location
                } else if idx + 1 == segments.count {
                    endLoc = totalLen
                } else {
                    endLoc = range.location + range.length
                }
                if endLoc > startLoc {
                    text = nsFormatted.substring(with: NSRange(location: startLoc, length: endLoc - startLoc))
                }
            }

            if !text.isEmpty {
                pieces.append(TimedPiece(text: text, startMS: segStart, endMS: segEnd))
                // SFTranscriptionSegment.confidence == 0.0 means confidence is unavailable (not 0%).
                if seg.confidence > 0, !TranscriptText.spokenText(text).isEmpty {
                    confidences.append((segStart, Double(seg.confidence)))
                }
            }
        }
        return SFSpeechSliceResult(pieces: pieces, confidences: confidences)
    }

    public static func buildSFSpeechWindows(
        speech: [SpeechSpan],
        pauses: [PauseSpan],
        durationMS: Int64,
        skipsSilent: Bool,
        maxWindowMS: Int64 = 45_000
    ) -> [(startMS: Int64, endMS: Int64)] {
        guard durationMS > 0 else { return [] }
        let sorted = speech.filter { $0.endMS > $0.startMS }.sorted { $0.startMS < $1.startMS }
        var merged: [(startMS: Int64, endMS: Int64)] = []
        if sorted.isEmpty {
            if skipsSilent { return [] }
            merged = [(0, durationMS)]
        } else {
            for span in sorted {
                let paddedStart = max(0, span.startMS - 300)
                let paddedEnd = min(durationMS, span.endMS + 400)
                if let last = merged.last, paddedStart <= last.endMS + 1500 {
                    merged[merged.count - 1].endMS = max(last.endMS, paddedEnd)
                } else {
                    merged.append((paddedStart, paddedEnd))
                }
            }
        }

        var result: [(startMS: Int64, endMS: Int64)] = []
        for win in merged {
            var cursor = win.startMS
            while win.endMS - cursor > maxWindowMS {
                let targetMax = cursor + maxWindowMS
                let preferredMin = cursor + min(15_000, maxWindowMS / 2)
                let splitPoint: Int64
                if let pause = pauses.last(where: {
                    let mid = ($0.startMS + $0.endMS) / 2
                    return mid >= preferredMin && mid <= targetMax
                }) {
                    splitPoint = (pause.startMS + pause.endMS) / 2
                } else {
                    splitPoint = targetMax
                }
                if splitPoint > cursor {
                    result.append((cursor, splitPoint))
                    cursor = splitPoint
                } else {
                    break
                }
            }
            if win.endMS > cursor {
                result.append((cursor, win.endMS))
            }
        }
        return result
    }

    private static func writeSlice(from audioFile: AVAudioFile, startMS: Int64, endMS: Int64) throws -> URL? {
        let sampleRate = audioFile.processingFormat.sampleRate
        guard sampleRate > 0, endMS > startMS else { return nil }
        let startFrame = max(0, min(audioFile.length, AVAudioFramePosition(Double(startMS) / 1000.0 * sampleRate)))
        let endFrame = max(startFrame, min(audioFile.length, AVAudioFramePosition(Double(endMS) / 1000.0 * sampleRate)))
        var remaining = endFrame - startFrame
        guard remaining > 0 else { return nil }

        let monoSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let sliceURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("aear-sf-\(UUID().uuidString.prefix(8)).caf")
        let outFile = try AVAudioFile(forWriting: sliceURL, settings: monoSettings, commonFormat: .pcmFormatFloat32, interleaved: false)

        audioFile.framePosition = startFrame
        let batch: AVAudioFrameCount = 16384
        guard let buf = AVAudioPCMBuffer(pcmFormat: audioFile.processingFormat, frameCapacity: batch) else {
            return nil
        }
        while remaining > 0 {
            let toRead = AVAudioFrameCount(min(Int64(batch), remaining))
            buf.frameLength = 0
            try audioFile.read(into: buf, frameCount: toRead)
            if buf.frameLength == 0 { break }
            try outFile.write(from: buf)
            remaining -= Int64(buf.frameLength)
        }
        audioFile.framePosition = 0
        return sliceURL
    }

    // MARK: - Subprocess Speech Worker (Resets Stale XPC Connections After Sleep)

    public static let workerOutputPrefix = "AEAR_WORKER_JSON:"

    /// Extracts the framed `FileTranscription` JSON payload from worker stdout (ignoring any
    /// diagnostic lines written by CoreML / FluidAudio ahead of it).
    public static func parseWorkerOutput(_ data: Data) throws -> FileTranscription {
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.split(whereSeparator: \.isNewline).reversed()
        for line in lines {
            if line.hasPrefix(workerOutputPrefix) {
                let jsonStr = String(line.dropFirst(workerOutputPrefix.count))
                if let jsonData = jsonStr.data(using: .utf8) {
                    return try JSONDecoder().decode(FileTranscription.self, from: jsonData)
                }
            }
        }
        throw SpeechEngineError.analysisFailed("转写子进程未返回有效结果")
    }

    /// Headless entrypoint invoked by `AearApp.main()` when launched with `--transcribe-worker`.
    /// Runs without AppKit/UI so it gets a brand-new `localspeechrecognition` XPC connection and exits.
    public static func runWorkerCLIAndExit(arguments: [String]) -> Never {
        guard let flagIdx = arguments.firstIndex(of: "--transcribe-worker"),
              flagIdx + 1 < arguments.count else {
            FileHandle.standardError.write(Data("missing file path for --transcribe-worker\n".utf8))
            Darwin.exit(2)
        }
        let filePath = arguments[flagIdx + 1]
        var localeID = "zh-CN"
        if let locIdx = arguments.firstIndex(of: "--locale"), locIdx + 1 < arguments.count {
            localeID = arguments[locIdx + 1]
        }
        Task.detached(priority: .utility) {
            do {
                let engine = SpeechEngine(locale: Locale(identifier: localeID))
                let result = try await engine.transcribe(fileURL: URL(fileURLWithPath: filePath))
                let data = try JSONEncoder().encode(result)
                FileHandle.standardOutput.write(Data("\n\(workerOutputPrefix)".utf8))
                FileHandle.standardOutput.write(data)
                FileHandle.standardOutput.write(Data("\n".utf8))
                Darwin.exit(0)
            } catch {
                let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                FileHandle.standardError.write(Data("\(msg)\n".utf8))
                Darwin.exit(1)
            }
        }
        dispatchMain()
    }

    private func transcribeViaWorkerSubprocess(fileURL: URL) async throws -> FileTranscription? {
        if ProcessInfo.processInfo.environment["AEAR_SUBPROCESS_WORKER"] == "1" {
            return nil
        }
        guard let execURL = Bundle.main.executableURL,
              (Bundle.main.bundleIdentifier == "com.four.aear" || execURL.lastPathComponent == "A-ear"),
              FileManager.default.isExecutableFile(atPath: execURL.path) else {
            return nil
        }

        let proc = Process()
        proc.executableURL = execURL
        proc.arguments = ["--transcribe-worker", fileURL.path, "--locale", locale.identifier]
        var env = ProcessInfo.processInfo.environment
        env["AEAR_SUBPROCESS_WORKER"] = "1"
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let outDataBox = WorkerDataBox()
        let errDataBox = WorkerDataBox()
        let readGroup = DispatchGroup()

        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            outDataBox.set(outPipe.fileHandleForReading.readDataToEndOfFile())
            readGroup.leave()
        }
        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            errDataBox.set(errPipe.fileHandleForReading.readDataToEndOfFile())
            readGroup.leave()
        }

        let workerTimeout = min(max(timeoutSeconds, 30), 300)
        return try await withCheckedThrowingContinuation { continuation in
            let state = WorkerFinishBox(continuation: continuation)

            proc.terminationHandler = { finishedProc in
                readGroup.wait()
                if finishedProc.terminationStatus == 0 {
                    do {
                        let parsed = try Self.parseWorkerOutput(outDataBox.get())
                        state.finish(.success(parsed))
                    } catch {
                        state.finish(.failure(error))
                    }
                } else {
                    let errStr = String(decoding: errDataBox.get(), as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    state.finish(.failure(SpeechEngineError.analysisFailed(
                        errStr.isEmpty ? "转写子进程退出（\(finishedProc.terminationStatus)）" : errStr
                    )))
                }
            }

            do {
                try proc.run()
            } catch {
                state.finish(.success(nil))
                return
            }

            state.installTimeout(seconds: workerTimeout) {
                if proc.isRunning { proc.terminate() }
            }
        }
    }

    /// System speech-recognition permission; `request` triggers the system prompt when undetermined.
    public static func authorization(request: Bool) async -> String {
        if request {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                SFSpeechRecognizer.requestAuthorization { _ in continuation.resume() }
            }
        }
        switch SFSpeechRecognizer.authorizationStatus() {
        case .notDetermined: return "notDetermined"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .authorized: return "authorized"
        @unknown default: return "unknown"
        }
    }

    // MARK: - Internals

    /// What one recogniser run produced, whatever the module.
    struct RecognitionRun {
        var results: [PhraseSnapshot]
        /// Speech the system detector found; nil when it did not run.
        var detected: [SpeechSpan]?
    }

    /// One result reduced to what `finish` needs, so both transcribers share the code.
    struct PhraseSnapshot {
        var startMS: Int64
        var endMS: Int64
        var text: AttributedString
        var isFinal: Bool
        var finalizedAtMS: Int64?
    }

    @available(macOS 26.0, *)
    private static func mapSensitivity(_ level: DetectorSensitivity) -> SpeechDetector.SensitivityLevel {
        switch level {
        case .low: return .low
        case .medium: return .medium
        case .high: return .high
        }
    }

    /// Runs the recogniser, with the speech detector when it is wanted. A detector that cannot
    /// run here (missing asset, older system) costs a retry without it, never the chunk.
    @available(macOS 26.0, *)
    private func recognize(_ module: any SpeechModule, audioFile: AVAudioFile, convert: Bool, target: AVAudioFormat?,
                           details: inout [String]) async throws -> RecognitionRun {
        if let sensitivity = detectorSensitivity {
            let detector = SpeechDetector(detectionOptions: .init(sensitivityLevel: Self.mapSensitivity(sensitivity)), reportResults: true)
            do {
                return try await Self.run(module, detector: detector, audioFile: audioFile, convert: convert, target: target)
            } catch {
                if verbose { details.append("语音检测器不可用，改为只用识别器：\(error.localizedDescription)") }
                audioFile.framePosition = 0
            }
        }
        return try await Self.run(module, detector: nil, audioFile: audioFile, convert: convert, target: target)
    }

    @available(macOS 26.0, *)
    private static func run(_ module: any SpeechModule, detector: SpeechDetector?, audioFile: AVAudioFile, convert: Bool,
                            target: AVAudioFormat?) async throws -> RecognitionRun {
        switch module {
        case let speech as SpeechTranscriber:
            return try await analyze(speech, detector: detector, audioFile: audioFile, convert: convert, target: target)
        case let dictation as DictationTranscriber:
            return try await analyze(dictation, detector: detector, audioFile: audioFile, convert: convert, target: target)
        default:
            throw SpeechEngineError.transcriberUnavailable
        }
    }

    /// The first module that supports the locale and has its model installed, attempting
    /// one rate-limited reinstall if macOS evicted the asset overnight.
    @available(macOS 26.0, *)
    private func resolvedModuleWithAutoHeal() async throws -> (SpeechEngineKind, any SpeechModule) {
        do {
            return try await resolvedModule()
        } catch SpeechEngineError.assetsNotInstalled {
            await ModernAssetHealer.shared.healIfDue(locale: locale)
            return try await resolvedModule()
        }
    }

    /// The first module that supports the locale and has its model installed, checked once.
    @available(macOS 26.0, *)
    private func resolvedModule() async throws -> (SpeechEngineKind, any SpeechModule) {
        let order: [SpeechEngineKind] = kind.map { [$0] } ?? [.speechTranscriber, .dictationTranscriber]
        var supported = false
        for candidate in order {
            guard let module = await Self.module(candidate, locale: locale) else { continue }
            supported = true
            if await AssetInventory.status(forModules: [module]) == .installed { return (candidate, module) }
        }
        if supported { throw SpeechEngineError.assetsNotInstalled(locale.identifier) }
        throw SpeechEngineError.localeNotSupported(locale.identifier)
    }

    /// SpeechTranscriber when it exists and supports the locale, otherwise nil.
    @available(macOS 26.0, *)
    private static func speechModule(_ locale: Locale) async -> SpeechTranscriber? {
        guard SpeechTranscriber.isAvailable, await SpeechTranscriber.supportedLocale(equivalentTo: locale) != nil else { return nil }
        return SpeechTranscriber(locale: locale, preset: speechPreset)
    }

    @available(macOS 26.0, *)
    private static func dictationModule(_ locale: Locale) async -> DictationTranscriber? {
        guard await DictationTranscriber.supportedLocale(equivalentTo: locale) != nil else { return nil }
        return DictationTranscriber(locale: locale, contentHints: [.farField], transcriptionOptions: [.punctuation],
                                    reportingOptions: [], attributeOptions: [.audioTimeRange, .transcriptionConfidence])
    }

    @available(macOS 26.0, *)
    private static func module(_ kind: SpeechEngineKind, locale: Locale) async -> (any SpeechModule)? {
        switch kind {
        case .speechTranscriber: return await speechModule(locale)
        case .dictationTranscriber: return await dictationModule(locale)
        case .sfSpeechRecognizer: return nil
        }
    }

    /// True when the system has a download ready for these modules.
    @available(macOS 26.0, *)
    private static func installationPending(_ module: any SpeechModule) async -> Bool {
        do {
            return try await AssetInventory.assetInstallationRequest(supporting: [module]) != nil
        } catch {
            return false
        }
    }

    @available(macOS 26.0, *)
    private static func name(of status: AssetInventory.Status) -> String {
        switch status {
        case .unsupported: return "unsupported"
        case .supported: return "supported"
        case .downloading: return "downloading"
        case .installed: return "installed"
        @unknown default: return "unknown"
        }
    }

    private static func describe(_ formats: [AVAudioFormat]) -> [String] {
        formats.map {
            let format: String
            switch $0.commonFormat {
            case .pcmFormatFloat32: format = "Float32"
            case .pcmFormatFloat64: format = "Float64"
            case .pcmFormatInt16: format = "Int16"
            case .pcmFormatInt32: format = "Int32"
            case .otherFormat: format = "other"
            @unknown default: format = "raw\($0.commonFormat.rawValue)"
            }
            return "\(Int($0.sampleRate)) Hz \($0.channelCount) ch \(format)"
        }
    }

    /// The module's format that best matches the file's own sample rate.
    private static func preferredFormat(in compatible: [AVAudioFormat], sampleRate: Double) -> AVAudioFormat? {
        compatible.first { $0.sampleRate == sampleRate } ?? compatible.max { $0.sampleRate < $1.sampleRate }
    }

    /// Feeds the file to the analyzer and returns once every result has been delivered.
    @available(macOS 26.0, *)
    private static func analyze<Module: SpeechModule>(_ module: Module, detector: SpeechDetector?, audioFile: AVAudioFile,
                                                      convert: Bool, target: AVAudioFormat?) async throws -> RecognitionRun
    where Module.Result: PhraseResult {
        let analyzer = SpeechAnalyzer(modules: detector.map { [$0, module] } ?? [module])
        let box = ResultBox<PhraseSnapshot>()
        let results = module.results
        let collector = Task<Void, Never> {
            do {
                for try await result in results {
                    guard let start = milliseconds(result.range.start), let end = milliseconds(result.range.end) else { continue }
                    box.append(PhraseSnapshot(startMS: start, endMS: end, text: result.text, isFinal: result.isFinal,
                                              finalizedAtMS: milliseconds(result.resultsFinalizationTime)))
                }
                box.finish(nil)
            } catch {
                box.finish(error)
            }
        }
        defer { collector.cancel() }

        let detections = ResultBox<SpeechSpan>()
        var detectorCollector: Task<Void, Never>?
        if let detector {
            let stream = detector.results
            detectorCollector = Task<Void, Never> {
                do {
                    for try await result in stream {
                        guard result.speechDetected else { continue }
                        guard let start = milliseconds(result.range.start), let end = milliseconds(result.range.end),
                              end > start else { continue }
                        detections.append(SpeechSpan(startMS: max(start, 0), endMS: end))
                    }
                    detections.finish(nil)
                } catch {
                    detections.finish(error)
                }
            }
        }
        defer { detectorCollector?.cancel() }

        if !convert {
            let last: CMTime?
            do {
                last = try await analyzer.analyzeSequence(from: audioFile)
            } catch {
                throw SpeechEngineError.analysisFailed("analyzeSequence：\(error)")
            }
            try await Self.settle(analyzer, last: last)
        } else {
            let inputs = try convertedInputs(from: audioFile, to: target)
            let last: CMTime?
            do {
                last = try await analyzer.analyzeSequence(inputs)
            } catch {
                throw SpeechEngineError.analysisFailed("analyzeSequence(converted)：\(error)")
            }
            try await Self.settle(analyzer, last: last)
        }

        // The results stream ends when the analyzer finishes; a stuck stream must not hang a chunk queue.
        let finished = await box.waitUntilFinished(timeout: 10)
        if !finished {
            await analyzer.cancelAndFinishNow()
            if box.items.isEmpty { throw SpeechEngineError.timedOut }
        }
        if let failure = box.error {
            throw SpeechEngineError.analysisFailed(failure.localizedDescription)
        }
        var detected: [SpeechSpan]?
        if detector != nil {
            // The detector finishes with the analyzer; if it did not report, it does not decide.
            let detectorDone = await detections.waitUntilFinished(timeout: 2)
            if detectorDone, detections.error == nil {
                detected = VoiceActivity.union(detections.items, [])
            }
        }
        return RecognitionRun(results: box.items, detected: detected)
    }

    @available(macOS 26.0, *)
    private static func settle(_ analyzer: SpeechAnalyzer, last: CMTime?) async throws {
        guard let last else {
            await analyzer.cancelAndFinishNow()
            return
        }
        do {
            try await analyzer.finalizeAndFinish(through: last)
        } catch {
            throw SpeechEngineError.analysisFailed("finalizeAndFinish：\(error)")
        }
    }

    /// Re-reads the file in a format the module accepts. Only needed for audio not recorded by A-ear.
    @available(macOS 26.0, *)
    private static func convertedInputs(from audioFile: AVAudioFile, to target: AVAudioFormat?) throws -> AsyncStream<AnalyzerInput> {
        guard let target, let converter = AVAudioConverter(from: audioFile.processingFormat, to: target) else {
            throw SpeechEngineError.analysisFailed("没有可用的音频格式转换")
        }
        return AsyncStream(AnalyzerInput.self, bufferingPolicy: .unbounded) { continuation in
            let task = Task<Void, Never> {
                let blockSize: AVAudioFrameCount = 8192
                let sourceFormat = audioFile.processingFormat
                let ratio = target.sampleRate / sourceFormat.sampleRate
                let capacity = AVAudioFrameCount(Double(blockSize) * ratio) + 16
                guard let read = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: blockSize) else {
                    continuation.finish()
                    return
                }
                while !Task.isCancelled {
                    do {
                        try audioFile.read(into: read, frameCount: blockSize)
                    } catch {
                        break
                    }
                    if read.frameLength == 0 { break }
                    // Each input keeps its own buffer: the analyzer may still hold the previous one.
                    guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { break }
                    var error: NSError?
                    var consumed = false
                    let status = converter.convert(to: out, error: &error, withInputFrom: { _, outStatus in
                        if consumed {
                            outStatus.pointee = .noDataNow
                            return nil
                        }
                        consumed = true
                        outStatus.pointee = .haveData
                        return read
                    })
                    if status == .error { break }
                    if out.frameLength > 0 { continuation.yield(AnalyzerInput(buffer: out)) }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    @available(macOS 26.0, *)
    private static var speechPreset: SpeechTranscriber.Preset {
        SpeechTranscriber.Preset(
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: [.audioTimeRange, .transcriptionConfidence]
        )
    }

    @available(macOS 26.0, *)
    private func finish(_ run: RecognitionRun, engine: SpeechEngineKind, durationMS: Int64, activity: ActivityReport,
                        neuralSpeech: [SpeechSpan]?, details initial: [String]) -> FileTranscription {
        var details = initial
        // Prefer Silero VAD speech spans when available; fall back to energy spans otherwise.
        let baseSpeech = neuralSpeech ?? activity.speech
        let speech = VoiceActivity.union(baseSpeech, run.detected ?? [])
        if verbose {
            if let detected = run.detected {
                let total = detected.reduce(Int64(0)) { $0 + $1.durationMS }
                details.append("语音检测器：\(detected.count) 段共 \(String(format: "%.1f", Double(total) / 1000)) 秒")
            }
            if !activity.pauses.isEmpty {
                details.append("静音段 \(activity.pauses.count) 个：" + activity.pauses.prefix(60).map { "\($0.startMS)–\($0.endMS)" }.joined(separator: " "))
            }
        }

        var candidates: [SpeechGate.Candidate] = []
        var seen: Set<TranscribedSegment> = []
        for result in run.results {
            let start = result.startMS, end = result.endMS
            guard start >= 0, end > start else { continue }
            let attributed = result.text
            guard !TranscriptText.spokenText(String(attributed.characters)).isEmpty else { continue }

            var lines: [String] = []
            if verbose {
                let finalizedAt = result.finalizedAtMS.map(String.init) ?? "未定"
                lines.append("result \(start)–\(end) ms  isFinal=\(result.isFinal)  finalizedAt=\(finalizedAt)")
            }
            // Each run carries its own time range (per character for SpeechTranscriber, per word
            // for DictationTranscriber), which is what makes a sentence startable at its first sound.
            var pieces: [TimedPiece] = []
            var confidences: [(startMS: Int64, value: Double)] = []
            for part in attributed.runs {
                let piece = String(attributed[part.range].characters)
                let confidence = part.transcriptionConfidence
                guard let span = part.audioTimeRange else {
                    // Characters the recogniser left untimed stay with the piece before them.
                    if pieces.isEmpty {
                        pieces.append(TimedPiece(text: piece, startMS: start, endMS: end))
                    } else {
                        pieces[pieces.count - 1].text += piece
                    }
                    if verbose { lines.append("    [无时间] \(piece)") }
                    continue
                }
                guard let pieceStart = Self.milliseconds(span.start), let pieceEnd = Self.milliseconds(span.end), pieceStart >= 0 else { continue }
                pieces.append(TimedPiece(text: piece, startMS: pieceStart, endMS: max(pieceEnd, pieceStart)))
                if let confidence, !TranscriptText.spokenText(piece).isEmpty {
                    confidences.append((pieceStart, confidence))
                }
                if verbose {
                    let shown = confidence.map { String(format: " %.2f", $0) } ?? ""
                    lines.append("    [\(pieceStart)–\(pieceEnd)\(shown)] \(piece)")
                }
            }
            if verbose { details.append(lines.joined(separator: "\n")) }

            // Only the pauses inside this utterance can break it.
            let inside = activity.pauses.filter { $0.endMS > start && $0.startMS < end }
            for segment in TranscriptText.sentences(from: pieces, endMS: end, pauses: inside) {
                guard seen.insert(segment).inserted else { continue }
                let own = confidences.filter { $0.startMS >= segment.startMS && $0.startMS < segment.endMS }.map(\.value)
                let mean = own.isEmpty ? nil : own.reduce(0, +) / Double(own.count)
                candidates.append(SpeechGate.Candidate(segment: segment, confidence: mean))
            }
        }

        var segments: [TranscribedSegment] = []
        var dropped = 0
        for candidate in candidates {
            if !filtersNoise || SpeechGate.keep(candidate, speech: speech, settings: gate) {
                segments.append(candidate.segment)
            } else {
                dropped += 1
                if verbose {
                    let confidence = candidate.confidence.map { String(format: "%.2f", $0) } ?? "无"
                    let overlap = VoiceActivity.overlapMS(speech, start: candidate.segment.startMS, end: candidate.segment.endMS)
                    details.append("丢弃 [\(candidate.segment.startMS)–\(candidate.segment.endMS)] 置信度 \(confidence) 语音重叠 \(overlap) ms：\(candidate.segment.text)")
                }
            }
        }
        segments.sort { $0.startMS < $1.startMS }
        return FileTranscription(
            engine: engine,
            localeIdentifier: locale.identifier,
            durationMS: durationMS,
            elapsedMS: 0,
            segments: segments,
            pauses: activity.pauses,
            speech: speech,
            skippedRecognition: false,
            droppedSegments: dropped,
            details: details
        )
    }

    /// Whole milliseconds, or nil for a time the recogniser left indefinite.
    private static func milliseconds(_ time: CMTime) -> Int64? {
        let seconds = CMTimeGetSeconds(time)
        guard seconds.isFinite else { return nil }
        return Int64((seconds * 1000).rounded())
    }
}

/// What both transcribers' results have in common.
@available(macOS 26.0, *)
protocol PhraseResult: SpeechModuleResult {
    var text: AttributedString { get }
}

@available(macOS 26.0, *)
extension SpeechTranscriber.Result: PhraseResult {}
@available(macOS 26.0, *)
extension DictationTranscriber.Result: PhraseResult {}

private final class WorkerDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    func set(_ data: Data) {
        lock.lock()
        storage = data
        lock.unlock()
    }

    func get() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

private final class WorkerFinishBox: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false
    private var timeoutTask: Task<Void, Never>?
    private let continuation: CheckedContinuation<FileTranscription?, Error>

    init(continuation: CheckedContinuation<FileTranscription?, Error>) {
        self.continuation = continuation
    }

    func installTimeout(seconds: Double, onExpire: @escaping @Sendable () -> Void) {
        lock.lock()
        if resumed {
            lock.unlock()
            return
        }
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            onExpire()
            self?.finish(.failure(SpeechEngineError.timedOut))
        }
        lock.unlock()
    }

    func finish(_ result: Result<FileTranscription?, Error>) {
        lock.lock()
        guard !resumed else {
            lock.unlock()
            return
        }
        resumed = true
        let t = timeoutTask
        timeoutTask = nil
        lock.unlock()
        t?.cancel()
        continuation.resume(with: result)
    }
}

/// Collects results on a background task while the analyzer runs.
private final class ResultBox<Result>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Result] = []
    private var failure: Error?
    private var done = false
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return done
    }

    var items: [Result] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var error: Error? {
        lock.lock()
        defer { lock.unlock() }
        return failure
    }

    func append(_ result: Result) {
        lock.lock()
        storage.append(result)
        lock.unlock()
    }

    func finish(_ error: Error?) {
        lock.lock()
        failure = error
        done = true
        let pending = waiters
        waiters = []
        lock.unlock()
        for waiter in pending { waiter.resume(returning: true) }
    }

    /// Returns as soon as the stream ends (true) or after `timeout` seconds (false), without polling.
    func waitUntilFinished(timeout: Double) async -> Bool {
        let timer = Task {
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            self.expire()
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { continuation in
            lock.lock()
            if done {
                lock.unlock()
                continuation.resume(returning: true)
                return
            }
            waiters.append(continuation)
            lock.unlock()
        }
    }

    private func expire() {
        lock.lock()
        let pending = waiters
        waiters = []
        let finished = done
        lock.unlock()
        for waiter in pending { waiter.resume(returning: finished) }
    }
}
