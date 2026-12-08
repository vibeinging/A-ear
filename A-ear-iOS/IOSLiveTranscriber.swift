import AVFoundation
import AearCore
import CoreMedia
import Foundation
import Speech
@preconcurrency import AVFAudio

/// One live-transcribed utterance displayed immediately under the iPhone record button.
struct IOSLiveUtterance: Equatable, Sendable, Identifiable {
    let id: UUID
    var startMS: Int64
    var text: String
    var isFinal: Bool

    init(id: UUID = UUID(), startMS: Int64, text: String, isFinal: Bool) {
        self.id = id
        self.startMS = startMS
        self.text = text
        self.isFinal = isFinal
    }
}

/// Streams live 16 kHz mono Float32 PCM buffers into on-device iOS `SpeechAnalyzer` so spoken
/// words appear within 1–2 seconds without blocking background audio capture.
final class IOSLiveTranscriber: @unchecked Sendable {
    static let pcm16kFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )!

    let locale: Locale
    var onUpdate: (@Sendable (_ finalized: [IOSLiveUtterance], _ volatile: IOSLiveUtterance?) -> Void)?

    private let lock = NSLock()
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var sessionTask: Task<Void, Never>?
    private var sessionID = UUID()
    private var finalized: [IOSLiveUtterance] = []
    private var volatile: IOSLiveUtterance?
    private var running = false

    init(locale: Locale = Locale(identifier: "zh-CN")) {
        self.locale = locale
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    func ensureRunning(anchorMS: Int64 = DayTime.nowMS()) {
        if !isRunning {
            start(anchorMS: anchorMS, clearHistory: false)
        }
    }

    func start(anchorMS: Int64 = DayTime.nowMS(), clearHistory: Bool = false) {
        _ = stopSessionOnly(keepFinalized: !clearHistory, promoteVolatile: !clearHistory)
        let id = UUID()
        lock.lock()
        sessionID = id
        running = true
        volatile = nil
        if clearHistory {
            finalized = []
        }
        let snapFinal = finalized
        let handler = onUpdate
        lock.unlock()
        if clearHistory {
            handler?(snapFinal, nil)
        }

        let task = Task<Void, Never>(priority: .userInitiated) { [weak self] in
            await self?.runSession(id: id, anchorMS: anchorMS)
        }
        lock.lock()
        sessionTask = task
        lock.unlock()
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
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

    func stop(keepFinalized: Bool = true) {
        _ = stopSessionOnly(keepFinalized: keepFinalized, promoteVolatile: keepFinalized)
    }

    func stopAndWait(keepFinalized: Bool = true) async {
        let task = stopSessionOnly(keepFinalized: keepFinalized, promoteVolatile: keepFinalized)
        await task?.value
    }

    func snapshotUtterances(inStartMS startMS: Int64, endMS: Int64) -> [IOSLiveUtterance] {
        lock.lock()
        var items = finalized
        if let draft = volatile, !TranscriptText.spokenText(draft.text).isEmpty {
            items.append(IOSLiveUtterance(id: draft.id, startMS: draft.startMS, text: draft.text, isFinal: true))
        }
        lock.unlock()
        let lower = startMS - 3_000
        let upper = endMS + 3_000
        return items.filter {
            !TranscriptText.spokenText($0.text).isEmpty && $0.startMS >= lower && $0.startMS <= upper
        }
    }

    // MARK: - Internals

    @discardableResult
    private func stopSessionOnly(keepFinalized: Bool, promoteVolatile: Bool) -> Task<Void, Never>? {
        lock.lock()
        running = false
        let oldContinuation = continuation
        let oldTask = sessionTask
        continuation = nil
        converter = nil
        targetFormat = nil
        sessionTask = nil

        if keepFinalized {
            if promoteVolatile,
               let draft = volatile,
               !TranscriptText.spokenText(draft.text).isEmpty {
                finalized.append(IOSLiveUtterance(id: draft.id, startMS: draft.startMS, text: draft.text, isFinal: true))
                if finalized.count > 200 {
                    finalized.removeFirst(finalized.count - 200)
                }
            }
            volatile = nil
        } else {
            finalized = []
            volatile = nil
        }
        let snapFinal = finalized
        let handler = onUpdate
        lock.unlock()

        oldContinuation?.finish()
        oldTask?.cancel()
        handler?(snapFinal, nil)
        return oldTask
    }

    private func runSession(id: UUID, anchorMS: Int64) async {
        guard SpeechTranscriber.isAvailable,
              await SpeechTranscriber.supportedLocale(equivalentTo: locale) != nil else {
            markStoppedIfMatches(id: id)
            return
        }

        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: [.audioTimeRange, .transcriptionConfidence]
        )
        guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
            markStoppedIfMatches(id: id)
            return
        }

        let chosenFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber],
            considering: Self.pcm16kFormat
        ) ?? Self.pcm16kFormat

        let conv: AVAudioConverter?
        if chosenFormat == Self.pcm16kFormat {
            conv = nil
        } else {
            conv = AVAudioConverter(from: Self.pcm16kFormat, to: chosenFormat)
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        do {
            try await analyzer.prepareToAnalyze(in: chosenFormat)
        } catch {
            markStoppedIfMatches(id: id)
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
                    // Stream ended or cancelled.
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
        markStoppedIfMatches(id: id)
    }

    private func markStoppedIfMatches(id: UUID) {
        lock.lock()
        if sessionID == id {
            running = false
            continuation = nil
        }
        lock.unlock()
    }

    private func installStream(
        id: UUID,
        format: AVAudioFormat,
        converter: AVAudioConverter?,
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
                if mean < SpeechGate.standard.minimumConfidence {
                    clearVolatile(sessionID: id)
                    return
                }
                if spoken.count <= SpeechGate.standard.fillerLength,
                   mean < SpeechGate.standard.minimumFillerConfidence {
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
            finalized.append(IOSLiveUtterance(startMS: startMS, text: text, isFinal: true))
            if finalized.count > 200 {
                finalized.removeFirst(finalized.count - 200)
            }
            volatile = nil
        } else {
            volatile = IOSLiveUtterance(startMS: startMS, text: text, isFinal: false)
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
        from source: AVAudioPCMBuffer,
        target: AVAudioFormat,
        converter: AVAudioConverter?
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
        guard let copy = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: source.frameLength),
              let src = source.floatChannelData?[0], let dst = copy.floatChannelData?[0] else { return nil }
        dst.update(from: src, count: Int(source.frameLength))
        copy.frameLength = source.frameLength
        return copy
    }
}
