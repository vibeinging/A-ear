import Foundation

/// What a speech engine does, as far as the queue is concerned. `SpeechEngine` in AearAudio
/// conforms to it.
public protocol ChunkTranscribing: Sendable {
    /// Transcribes one finished chunk. Times are counted from the start of the file.
    func transcribeChunk(at fileURL: URL) async throws -> TranscriptOutcome
}

public struct TranscriptOutcome: Equatable, Sendable {
    public var engine: String
    public var segments: [TranscribedSegment]
    public var elapsedMS: Int64

    public init(engine: String = "", segments: [TranscribedSegment] = [], elapsedMS: Int64 = 0) {
        self.engine = engine
        self.segments = segments
        self.elapsedMS = elapsedMS
    }
}

public enum TranscriptionEvent: Equatable, Sendable {
    case finished(chunkID: Int64, state: TranscriptState, sentences: Int)
    case failed(chunkID: Int64, reason: String)
}

/// Transcribes finished chunks one at a time, oldest first. Each chunk gets its own session
/// in the engine, so one that fails or hangs costs only itself.
public actor TranscriptionQueue {
    /// A run stops after this many failures in a row: when the cause is a missing language
    /// pack or a refused permission, trying every chunk would only mark them all as failed.
    public static let failureLimit = 2

    private let store: Store
    private let transcriber: ChunkTranscribing
    private let clock: AearClock
    private let fileManager: FileManager
    private var failuresInARow = 0

    /// True while a run is going on.
    public private(set) var isRunning = false
    /// Delete the audio of chunks that turned out to hold no speech.
    public var deletesSilentAudio = false
    /// Reported on the queue's executor.
    public var onEvent: (@Sendable (TranscriptionEvent) -> Void)?

    public func setEventHandler(_ handler: @escaping @Sendable (TranscriptionEvent) -> Void) {
        onEvent = handler
    }

    public func setDeletesSilentAudio(_ deletes: Bool) {
        deletesSilentAudio = deletes
    }

    public init(
        store: Store, transcriber: ChunkTranscribing, clock: AearClock = SystemClock(), fileManager: FileManager = .default
    ) {
        self.store = store
        self.transcriber = transcriber
        self.clock = clock
        self.fileManager = fileManager
    }

    /// Transcribes everything that is waiting. A run already going on is not started again;
    /// it picks up whatever arrived meanwhile, because it looks again after each chunk.
    /// Returns `true` when the run aborted early after hitting `failureLimit` consecutive failures.
    @discardableResult
    public func run() async -> Bool {
        guard !isRunning else { return false }
        isRunning = true
        defer { isRunning = false }
        failuresInARow = 0
        while !Task.isCancelled, failuresInARow < Self.failureLimit,
              let chunk = (try? store.chunksAwaitingTranscription(limit: 1))?.first {
            await transcribe(chunk)
        }
        return failuresInARow >= Self.failureLimit
    }

    /// Chunks with audio that have never been attempted yet (excludes already-failed rows).
    public func untranscribedCount() -> Int {
        (try? store.untranscribedChunkCount()) ?? 0
    }

    /// Chunks whose audio is there and that still need transcribing, or a retry.
    public func pendingCount() -> Int {
        (try? store.chunksWithoutTranscript()) ?? 0
    }

    /// Forgets the failed attempts, so the next run tries those chunks again.
    public func retryFailed() {
        _ = try? store.retryFailedTranscripts()
    }

    private func transcribe(_ chunk: ChunkRecord) async {
        let audioURL = chunk.resolvedFileURL(fileManager: fileManager)
        guard fileManager.fileExists(atPath: audioURL.path) else {
            fail(chunk, reason: "录音文件不在了")
            return
        }
        let existingDrafts = (try? store.segments(chunkID: chunk.id)) ?? []
        do {
            let outcome = try await transcriber.transcribeChunk(at: audioURL)
            let segments = Self.place(outcome.segments, in: chunk)
            if segments.isEmpty, !existingDrafts.isEmpty {
                try store.recordTranscript(
                    TranscriptRecord(
                        chunkID: chunk.id,
                        state: .done,
                        engine: "liveDraftFallback",
                        elapsedMS: outcome.elapsedMS,
                        finishedMS: DayTime.milliseconds(of: clock.now())
                    ),
                    segments: existingDrafts
                )
                _ = try? store.reconcileOverlappingSegments(onDay: chunk.day)
                failuresInARow = 0
                onEvent?(.finished(chunkID: chunk.id, state: .done, sentences: existingDrafts.count))
                return
            }
            let state: TranscriptState = segments.isEmpty ? .empty : .done
            try store.recordTranscript(
                TranscriptRecord(
                    chunkID: chunk.id, state: state, engine: outcome.engine, elapsedMS: outcome.elapsedMS,
                    finishedMS: DayTime.milliseconds(of: clock.now())
                ),
                segments: segments
            )
            _ = try? store.reconcileOverlappingSegments(onDay: chunk.day)
            if state == .empty, deletesSilentAudio {
                _ = try? Housekeeper(store: store, clock: clock, fileManager: fileManager).removeAudio([chunk])
            }
            failuresInARow = 0
            onEvent?(.finished(chunkID: chunk.id, state: state, sentences: segments.count))
        } catch {
            fail(chunk, reason: Self.describe(error), preserving: existingDrafts)
        }
    }

    private func fail(_ chunk: ChunkRecord, reason: String, preserving existingDrafts: [SegmentRecord] = []) {
        try? store.recordTranscript(
            TranscriptRecord(
                chunkID: chunk.id, state: .failed, error: reason, finishedMS: DayTime.milliseconds(of: clock.now())
            ),
            segments: existingDrafts
        )
        failuresInARow += 1
        onEvent?(.failed(chunkID: chunk.id, reason: reason))
    }

    /// Puts the engine's times, counted from the chunk's own audio, on the wall clock.
    static func place(_ segments: [TranscribedSegment], in chunk: ChunkRecord) -> [SegmentRecord] {
        let end = chunk.startMS + chunk.durationMS
        var placed: [SegmentRecord] = []
        for segment in segments {
            guard !segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let start = min(max(chunk.startMS + segment.startMS, chunk.startMS), end)
            let stop = min(max(chunk.startMS + segment.endMS, start + 1), max(end, start + 1))
            placed.append(SegmentRecord(
                chunkID: chunk.id,
                startMS: start,
                endMS: stop,
                day: chunk.day,
                text: segment.text,
                speakerID: segment.speakerID,
                speakerLabel: segment.speakerLabel,
                speakerSource: segment.speakerSource
            ))
        }
        return placed
    }

    private static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}
