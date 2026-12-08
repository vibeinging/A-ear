import AVFoundation
import AearCore
import CoreMedia
import Foundation
import Speech
@preconcurrency import AVFAudio

/// One live-transcribed utterance from the chunk currently being recorded.
/// Replaced seamlessly by the offline chunk transcript once the chunk seals.
public struct LiveUtterance: Equatable, Sendable, Identifiable {
    public let id: UUID
    /// Wall-clock instant of the utterance's first sound.
    public var startMS: Int64
    public var text: String
    public var isFinal: Bool

    public init(id: UUID = UUID(), startMS: Int64, text: String, isFinal: Bool) {
        self.id = id
        self.startMS = startMS
        self.text = text
        self.isFinal = isFinal
    }
}

/// Streams live 16 kHz mono Float32 PCM buffers into macOS `SpeechAnalyzer` so the UI shows
/// spoken words within 1–2 seconds instead of waiting for a 5-minute chunk to seal.
///
/// Designed to never stall recording: `feed(_:)` drops buffers if the session is still starting
/// or the bounded stream is full, and all analyzer work happens on its own task.
public final class LiveTranscriber: @unchecked Sendable {
    public let locale: Locale
    /// Called on an arbitrary thread whenever finalized lines or the in-progress draft change.
    public var onUpdate: (@Sendable (_ finalized: [LiveUtterance], _ volatile: LiveUtterance?) -> Void)?

    private let lock = NSLock()
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var sessionTask: Task<Void, Never>?
    private var sessionID = UUID()
    private var sessionStartMS: Int64 = 0
    private var finalized: [LiveUtterance] = []
    private var volatile: LiveUtterance?
    private var running = false

    public init(locale: Locale = Locale(identifier: "zh-CN")) {
        self.locale = locale
    }

    /// Starts (or restarts) a streaming session anchored at `startMS` (wall-clock ms).
    public func start(anchorMS: Int64 = DayTime.nowMS()) {
        stopSessionOnly(clearState: false)
        let id = UUID()
        lock.lock()
        sessionID = id
        sessionStartMS = anchorMS
        running = true
        volatile = nil
        lock.unlock()

        let task = Task<Void, Never>(priority: .userInitiated) { [weak self] in
            await self?.runSession(id: id, anchorMS: anchorMS)
        }
        lock.lock()
        sessionTask = task
        lock.unlock()
    }

    /// Feeds one converted 16 kHz mono Float32 PCM buffer from `AudioRecorder`'s writer queue.
    public func feed(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }
        lock.lock()
        guard running, let continuation, let targetFormat else {
            lock.unlock()
            return
        }
        let converter = self.converter
        lock.unlock()

        guard let out = Self.makeInputBuffer(from: buffer, target: targetFormat, converter: converter) else { return }
        continuation.yield(AnalyzerInput(buffer: out))
    }

    /// Stops live transcription and clears any in-progress draft.
    public func stop() {
        stopSessionOnly(clearState: true)
    }

    /// Drops finalized live lines older than `cutoffMS` (called once the sealed chunk's offline
    /// transcript has been stored, so there is no gap or duplicate).
    public func discardFinalized(before cutoffMS: Int64) {
        lock.lock()
        finalized.removeAll { $0.startMS < cutoffMS }
        let snapFinal = finalized
        let snapVolatile = volatile
        let handler = onUpdate
        lock.unlock()
        handler?(snapFinal, snapVolatile)
    }

    // MARK: - Internals

    private func stopSessionOnly(clearState: Bool) {
        lock.lock()
        running = false
        let oldContinuation = continuation
        let oldTask = sessionTask
        continuation = nil
        converter = nil
        targetFormat = nil
        sessionTask = nil
        volatile = nil
        if clearState { finalized = [] }
        let snapFinal = finalized
        let handler = onUpdate
        lock.unlock()

        oldContinuation?.finish()
        oldTask?.cancel()
        if clearState { handler?(snapFinal, nil) }
    }

    private func runSession(id: UUID, anchorMS: Int64) async {
        guard SpeechTranscriber.isAvailable,
              await SpeechTranscriber.supportedLocale(equivalentTo: locale) != nil else { return }
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: [.audioTimeRange, .transcriptionConfidence]
        )
        guard await AssetInventory.status(forModules: [transcriber]) == .installed else { return }

        let chosenFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber],
            considering: AudioSettings.pcmFormat
        ) ?? AudioSettings.pcmFormat

        let conv: AVAudioConverter?
        if chosenFormat == AudioSettings.pcmFormat {
            conv = nil
        } else {
            conv = AVAudioConverter(from: AudioSettings.pcmFormat, to: chosenFormat)
        }

        let analyzer = SpeechAnalyzer(
            modules: [transcriber],
            options: SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .processLifetime)
        )
        do {
            try await analyzer.prepareToAnalyze(in: chosenFormat)
        } catch {
            return
        }

        let (stream, cont) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .bufferingNewest(64))
        guard installStream(id: id, format: chosenFormat, converter: conv, continuation: cont) else {
            cont.finish()
            return
        }

        do {
            try await analyzer.start(inputSequence: stream)
            await withTaskCancellationHandler {
                do {
                    for try await result in transcriber.results {
                        guard !Task.isCancelled else { break }
                        self.handle(result: result, sessionID: id, anchorMS: anchorMS)
                    }
                } catch {
                    // Stream cancelled or ended.
                }
            } onCancel: {
                Task {
                    await analyzer.cancelAndFinishNow()
                }
            }
            await analyzer.cancelAndFinishNow()
        } catch {
            await analyzer.cancelAndFinishNow()
        }
    }

    private func installStream(
        id: UUID, format: AVAudioFormat, converter: AVAudioConverter?,
        continuation: AsyncStream<AnalyzerInput>.Continuation
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard running, sessionID == id else { return false }
        targetFormat = format
        self.converter = converter
        self.continuation = continuation
        return true
    }

    private func handle(result: SpeechTranscriber.Result, sessionID id: UUID, anchorMS: Int64) {
        let raw = String(result.text.characters)
        let text = TranscriptText.normalize(raw)
        let spoken = TranscriptText.spokenText(text)

        let offsetSec = CMTimeGetSeconds(result.range.start)
        let startMS = offsetSec.isFinite && offsetSec >= 0
            ? anchorMS + Int64((offsetSec * 1000).rounded())
            : DayTime.nowMS()

        // Filter obvious low-confidence 1–2 char fillers on finalized results.
        if result.isFinal {
            guard !spoken.isEmpty else {
                clearVolatile(sessionID: id)
                return
            }
            let confs = result.text.runs.compactMap { run -> Double? in
                let piece = String(result.text[run.range].characters)
                guard !TranscriptText.spokenText(piece).isEmpty else { return nil }
                return run.transcriptionConfidence
            }
            if !confs.isEmpty {
                let mean = confs.reduce(0, +) / Double(confs.count)
                if mean < SpeechGate.standard.minimumConfidence { clearVolatile(sessionID: id); return }
                if spoken.count <= SpeechGate.standard.fillerLength, mean < SpeechGate.standard.minimumFillerConfidence {
                    clearVolatile(sessionID: id)
                    return
                }
            }
        } else if spoken.isEmpty {
            return
        }

        lock.lock()
        guard running, self.sessionID == id else {
            lock.unlock()
            return
        }
        if result.isFinal {
            finalized.append(LiveUtterance(startMS: startMS, text: text, isFinal: true))
            if finalized.count > 30 { finalized.removeFirst(finalized.count - 30) }
            volatile = nil
        } else {
            volatile = LiveUtterance(startMS: startMS, text: text, isFinal: false)
        }
        let snapFinal = finalized
        let snapVolatile = volatile
        let handler = onUpdate
        lock.unlock()
        handler?(snapFinal, snapVolatile)
    }

    private func clearVolatile(sessionID id: UUID) {
        lock.lock()
        guard running, self.sessionID == id, volatile != nil else {
            lock.unlock()
            return
        }
        volatile = nil
        let snapFinal = finalized
        let handler = onUpdate
        lock.unlock()
        handler?(snapFinal, nil)
    }

    private static func makeInputBuffer(
        from source: AVAudioPCMBuffer, target: AVAudioFormat, converter: AVAudioConverter?
    ) -> AVAudioPCMBuffer? {
        if let converter {
            let ratio = target.sampleRate / source.format.sampleRate
            let capacity = AVAudioFrameCount((Double(source.frameLength) * ratio).rounded(.up)) + 32
            guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: max(capacity, 1)) else { return nil }
            var consumed = false
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { _, outStatus in
                if consumed { outStatus.pointee = .noDataNow; return nil }
                consumed = true
                outStatus.pointee = .haveData
                return source
            }
            guard status != .error, out.frameLength > 0 else { return nil }
            return out
        }
        // Same format: copy into a dedicated buffer so the analyzer owns its memory.
        guard let copy = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: source.frameLength),
              let src = source.floatChannelData?[0], let dst = copy.floatChannelData?[0] else { return nil }
        dst.update(from: src, count: Int(source.frameLength))
        copy.frameLength = source.frameLength
        return copy
    }
}
