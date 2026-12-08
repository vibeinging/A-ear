import Accelerate
import AVFoundation
import AearCore
import CoreMedia
import Foundation
import Speech
@preconcurrency import AVFAudio

/// On-device iOS 26 speech transcription engine conforming to `AearCore.ChunkTranscribing`.
/// Shares `VoiceActivity`, `SpeechGate`, and `TranscriptText` with macOS A-ear.
struct IOSSpeechEngine: ChunkTranscribing, Sendable {
    var locale: Locale = Locale(identifier: "zh-CN")

    static let preset = SpeechTranscriber.Preset(
        transcriptionOptions: [],
        reportingOptions: [],
        attributeOptions: [.audioTimeRange, .transcriptionConfidence]
    )

    static func isModelInstalled(for locale: Locale = Locale(identifier: "zh-CN")) async -> Bool {
        guard SpeechTranscriber.isAvailable,
              await SpeechTranscriber.supportedLocale(equivalentTo: locale) != nil else { return false }
        let module = SpeechTranscriber(locale: locale, preset: preset)
        return await AssetInventory.status(forModules: [module]) == .installed
    }

    static func installModel(for locale: Locale = Locale(identifier: "zh-CN"), progress: (@Sendable (Double) -> Void)? = nil) async throws {
        guard SpeechTranscriber.isAvailable,
              await SpeechTranscriber.supportedLocale(equivalentTo: locale) != nil else {
            throw NSError(domain: "AearIOS", code: 1, userInfo: [NSLocalizedDescriptionKey: "当前设备不支持中文离线转写"])
        }
        let module = SpeechTranscriber(locale: locale, preset: preset)
        _ = try await AssetInventory.reserve(locale: locale)
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) else { return }
        let obs = request.progress.observe(\.fractionCompleted, options: [.new]) { p, _ in
            progress?(p.fractionCompleted)
        }
        defer { obs.invalidate() }
        try await request.downloadAndInstall()
    }

    func transcribeChunk(at fileURL: URL) async throws -> TranscriptOutcome {
        let startedAt = Date()
        guard SpeechTranscriber.isAvailable,
              await SpeechTranscriber.supportedLocale(equivalentTo: locale) != nil else {
            throw NSError(domain: "AearIOS", code: 2, userInfo: [NSLocalizedDescriptionKey: "离线语音识别不可用"])
        }
        let module = SpeechTranscriber(locale: locale, preset: Self.preset)
        guard await AssetInventory.status(forModules: [module]) == .installed else {
            throw NSError(domain: "AearIOS", code: 3, userInfo: [NSLocalizedDescriptionKey: "请先在「设备与同步」下载中文语音模型"])
        }

        let audioFile = try AVAudioFile(forReading: fileURL)
        let levels = Self.windowLevels(of: audioFile, windowMS: VoiceActivity.standard.windowMS)
        let activity = VoiceActivity.analyze(levels: levels)
        audioFile.framePosition = 0

        if !activity.hasCandidateSpeech {
            return TranscriptOutcome(
                engine: "speechTranscriber",
                segments: [],
                elapsedMS: Int64(Date().timeIntervalSince(startedAt) * 1000)
            )
        }

        let analyzer = SpeechAnalyzer(modules: [module])
        let collector = Task<[SpeechTranscriber.Result], Error> {
            var list: [SpeechTranscriber.Result] = []
            for try await result in module.results {
                list.append(result)
            }
            return list
        }

        let rawResults = try await withTaskCancellationHandler {
            let last = try await analyzer.analyzeSequence(from: audioFile)
            if let last {
                try await analyzer.finalizeAndFinish(through: last)
            } else {
                await analyzer.cancelAndFinishNow()
            }
            return try await collector.value
        } onCancel: {
            collector.cancel()
            Task {
                await analyzer.cancelAndFinishNow()
            }
        }

        var candidates: [SpeechGate.Candidate] = []
        var seen: Set<TranscribedSegment> = []
        for result in rawResults {
            guard let start = Self.ms(result.range.start), let end = Self.ms(result.range.end),
                  start >= 0, end > start else { continue }
            let attributed = result.text
            guard !TranscriptText.spokenText(String(attributed.characters)).isEmpty else { continue }

            var pieces: [TimedPiece] = []
            var confs: [(Int64, Double)] = []
            for part in attributed.runs {
                let piece = String(attributed[part.range].characters)
                let conf = part.transcriptionConfidence
                guard let span = part.audioTimeRange,
                      let pStart = Self.ms(span.start), let pEnd = Self.ms(span.end), pStart >= 0 else {
                    if pieces.isEmpty {
                        pieces.append(TimedPiece(text: piece, startMS: start, endMS: end))
                    } else {
                        pieces[pieces.count - 1].text += piece
                    }
                    continue
                }
                pieces.append(TimedPiece(text: piece, startMS: pStart, endMS: max(pEnd, pStart)))
                if let conf, !TranscriptText.spokenText(piece).isEmpty { confs.append((pStart, conf)) }
            }

            let inside = activity.pauses.filter { $0.endMS > start && $0.startMS < end }
            for segment in TranscriptText.sentences(from: pieces, endMS: end, pauses: inside) {
                guard seen.insert(segment).inserted else { continue }
                let own = confs.filter { $0.0 >= segment.startMS && $0.0 < segment.endMS }.map(\.1)
                let mean = own.isEmpty ? nil : own.reduce(0, +) / Double(own.count)
                candidates.append(SpeechGate.Candidate(segment: segment, confidence: mean))
            }
        }

        let kept = SpeechGate.filter(candidates, speech: activity.speech).sorted { $0.startMS < $1.startMS }
        return TranscriptOutcome(
            engine: "speechTranscriber",
            segments: kept,
            elapsedMS: Int64(Date().timeIntervalSince(startedAt) * 1000)
        )
    }

    private static func ms(_ time: CMTime) -> Int64? {
        let s = CMTimeGetSeconds(time)
        guard s.isFinite else { return nil }
        return Int64((s * 1000).rounded())
    }

    private static func windowLevels(of file: AVAudioFile, windowMS: Int) -> [Float] {
        let format = file.processingFormat
        let window = max(1, Int(format.sampleRate * Double(windowMS) / 1000))
        let block = AVAudioFrameCount(window * 100)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: block) else { return [] }
        var levels: [Float] = []
        while true {
            buffer.frameLength = 0
            do { try file.read(into: buffer, frameCount: block) } catch { break }
            let count = Int(buffer.frameLength)
            if count == 0 { break }
            guard let ptr = buffer.floatChannelData?[0] else { break }
            var start = 0
            while start < count {
                let len = min(window, count - start)
                var ms: Float = 0
                vDSP_measqv(ptr + start, 1, &ms, vDSP_Length(len))
                levels.append(10 * log10(max(ms, 1e-12)))
                start += len
            }
        }
        return levels
    }
}
