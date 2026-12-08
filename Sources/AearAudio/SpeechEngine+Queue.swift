import AearCore
import Foundation

extension SpeechEngine: ChunkTranscribing {
    public func transcribeChunk(at fileURL: URL) async throws -> TranscriptOutcome {
        let result = try await transcribe(fileURL: fileURL)
        return TranscriptOutcome(engine: result.engine.rawValue, segments: result.segments, elapsedMS: result.elapsedMS)
    }
}
