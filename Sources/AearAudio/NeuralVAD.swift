import AVFoundation
import AearCore
import FluidAudio
import Foundation

/// On-device neural voice activity detector powered by FluidAudio's CoreML Silero VAD.
///
/// Compared with energy-only VAD, Silero VAD distinguishes human speech from keyboard clicks,
/// desk knocks, fan hum, and ambient noise — and still catches quiet far-field speech next to
/// a loud near speaker. Falls back gracefully to `nil` if the model cannot be loaded.
public actor NeuralVAD {
    public static let shared = NeuralVAD()

    private var manager: VadManager?
    private var lastFailure: Date?
    /// Avoid hammering network/disk on every chunk if model load fails offline.
    private let retryCooldownSeconds: TimeInterval = 300

    private init() {}

    /// Detects human speech spans (in ms from start of file) using Silero VAD.
    /// Returns `nil` when the neural model is unavailable (callers fall back to energy VAD).
    public func speechSpans(in fileURL: URL) async -> [SpeechSpan]? {
        guard let vad = await loadManagerIfNeeded() else { return nil }
        guard let samples = try? VoiceprintService.readMono16k(fileURL), !samples.isEmpty else { return nil }
        return await speechSpans(in: samples, using: vad)
    }

    /// Detects human speech spans in 16 kHz mono Float32 samples.
    public func speechSpans(in samples: [Float]) async -> [SpeechSpan]? {
        guard let vad = await loadManagerIfNeeded(), !samples.isEmpty else { return nil }
        return await speechSpans(in: samples, using: vad)
    }

    private func speechSpans(in samples: [Float], using vad: VadManager) async -> [SpeechSpan]? {
        let segConfig = VadSegmentationConfig(
            minSpeechDuration: 0.15,
            minSilenceDuration: 0.25,
            speechPadding: 0.08
        )
        do {
            let segments = try await vad.segmentSpeech(samples, config: segConfig)
            return segments.compactMap { seg in
                let start = Int64((seg.startTime * 1000).rounded())
                let end = Int64((seg.endTime * 1000).rounded())
                guard end > start else { return nil }
                return SpeechSpan(startMS: max(0, start), endMS: end)
            }
        } catch {
            return nil
        }
    }

    private func loadManagerIfNeeded() async -> VadManager? {
        if let manager { return manager }
        if let lastFailure, Date().timeIntervalSince(lastFailure) < retryCooldownSeconds {
            return nil
        }
        do {
            let config = VadConfig(defaultThreshold: 0.45)
            let loaded = try await VadManager(config: config)
            manager = loaded
            lastFailure = nil
            return loaded
        } catch {
            lastFailure = Date()
            return nil
        }
    }
}
