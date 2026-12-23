import AVFoundation
import AearCore
import Foundation

/// Links sentences to speakers by voice: makes voiceprints for new sentences, keeps every
/// speaker's samples in step with what the user labelled, and recomputes automatic labels.
/// Labels set by hand are never changed here.
public actor SpeakerLinker {
    public let store: Store
    public let service: VoiceprintService
    public var settings: SpeakerMatcher.Settings
    private var stereoChunkCache: [Int64: Bool] = [:]

    public init(store: Store, service: VoiceprintService = VoiceprintService(), settings: SpeakerMatcher.Settings = .standard) {
        self.store = store
        self.service = service
        self.settings = settings
    }

    public func updateSettings(_ newSettings: SpeakerMatcher.Settings) {
        settings = newSettings
    }

    /// Enrolls a speaker from raw 16 kHz mono voice samples, saves the extracted CAM++ voiceprints,
    /// ensures missing chunk voiceprints are computed, and relinks all days.
    public func enroll(speakerID: String, samples: [Float], replaceExisting: Bool = false) async throws -> (samplesAdded: Int, relinked: Int) {
        let extracted = try await service.extractEnrollmentVoiceprints(from: samples)
        if replaceExisting {
            try store.deleteSpeakerEnrollments(speakerID: speakerID)
        }
        let now = DayTime.nowMS()
        for item in extracted {
            try store.addSpeakerEnrollment(
                speakerID: speakerID,
                vector: item.vector,
                speechMS: item.speechMS,
                model: VoiceprintService.modelName,
                createdMS: now
            )
        }
        _ = try? await makeMissingVoiceprints(limit: 400)
        let relinked = try relinkAll()
        return (extracted.count, relinked)
    }

    /// Removes directly enrolled voiceprints for `speakerID` and recomputes automatic labels.
    @discardableResult
    public func clearEnrollments(speakerID: String) throws -> Int {
        try store.deleteSpeakerEnrollments(speakerID: speakerID)
        return try relinkAll()
    }

    // MARK: - Voiceprints

    /// Makes voiceprints for sentences that have none yet, a chunk at a time. Returns how many
    /// sentences were looked at.
    @discardableResult
    public func makeMissingVoiceprints(limit: Int = 400) async throws -> Int {
        try? store.removeVoiceprints(notMadeBy: VoiceprintService.modelName)
        let waiting = try store.segmentsAwaitingVoiceprint(model: VoiceprintService.modelName, limit: limit)
        guard !waiting.isEmpty else { return 0 }
        for (chunkID, segments) in Dictionary(grouping: waiting, by: \.chunkID) {
            guard let chunk = try store.chunk(id: chunkID) else { continue }
            try await makeVoiceprints(chunk: chunk, segments: segments)
        }
        try adoptManualLabels()
        return waiting.count
    }

    /// Voiceprints for the sentences of one chunk (after it was transcribed).
    public func makeVoiceprints(chunk: ChunkRecord, segments: [SegmentRecord]? = nil) async throws {
        guard chunk.audioState == .kept, FileManager.default.fileExists(atPath: chunk.filePath) else { return }
        let targets = try segments ?? store.segments(chunkID: chunk.id)
        guard !targets.isEmpty else { return }
        for result in try await service.voiceprints(chunk: chunk, segments: targets) {
            if let vector = result.vector {
                try store.saveVoiceprint(
                    segmentID: result.segmentID,
                    vector: vector,
                    speechMS: result.speechMS,
                    model: VoiceprintService.modelName,
                    rmsDB: result.rmsDB
                )
            } else {
                try store.markNoVoiceprint(
                    segmentID: result.segmentID,
                    speechMS: result.speechMS,
                    model: VoiceprintService.modelName,
                    rmsDB: result.rmsDB
                )
            }
        }
    }

    /// Labels made by hand before a sentence had a voiceprint become samples once it has one.
    public func adoptManualLabels() throws {
        for segment in try store.manualLabelsWithoutSample() {
            guard let speakerID = segment.speakerID else { continue }
            try store.addSpeakerSample(speakerID: speakerID, segmentID: segment.id, negative: false)
        }
    }

    // MARK: - Labelling

    /// What one labelling did beyond the sentence itself, so it can be undone.
    public struct Outcome: Sendable {
        public var speakerID: String?
        public var speakerName: String?
        /// Other sentences of the same day that changed because of it.
        public var changes: [SpeakerChange]
        /// How many of those now carry `speakerID` (labelled or suggested).
        public var newlyLinked: Int {
            changes.filter { $0.speakerID == speakerID && speakerID != nil }.count
        }
    }

    /// The user says who spoke `segment` (nil: nobody known, or "not this suggestion").
    /// Updates samples, then recomputes the automatic labels of the sentence's day.
    public func label(_ segment: SegmentRecord, as speaker: SpeakerRecord?) async throws -> Outcome {
        let previous = try store.segments(chunkID: segment.chunkID).first { $0.id == segment.id } ?? segment
        try store.updateSegmentSpeaker(segmentID: segment.id, speakerID: speaker?.id, speakerLabel: speaker?.name, source: .manual)

        // What the voice got wrong is remembered, so it is not proposed again.
        if let wrong = previous.speakerID, !previous.isManuallyLabelled, wrong != speaker?.id {
            try store.addSpeakerSample(speakerID: wrong, segmentID: segment.id, negative: true)
        }
        if speaker == nil {
            for sibling in (try? store.segments(mergedInto: segment.id)) ?? [] where !sibling.isManuallyLabelled {
                try? store.updateSegmentSpeaker(segmentID: sibling.id, speakerID: nil, speakerLabel: nil, source: nil)
            }
        }
        try store.removePositiveSamples(segmentID: segment.id)
        if let speaker {
            try store.removeSpeakerSample(speakerID: speaker.id, segmentID: segment.id)
            try store.addSpeakerSample(speakerID: speaker.id, segmentID: segment.id, negative: false)
            if try store.voiceprint(segmentID: segment.id) == nil, let chunk = try store.chunk(id: segment.chunkID) {
                try? await makeVoiceprints(chunk: chunk)
            }
        }
        let changes = try relink(day: segment.day)
        return Outcome(speakerID: speaker?.id, speakerName: speaker?.name, changes: changes)
    }

    /// Turns down a suggestion: the sentence is not that speaker.
    public func reject(_ segment: SegmentRecord) async throws -> Outcome {
        if let suggested = segment.speakerID {
            try store.addSpeakerSample(speakerID: suggested, segmentID: segment.id, negative: true)
            for sibling in (try? store.segments(mergedInto: segment.id)) ?? []
                where sibling.speakerID == suggested && !sibling.isManuallyLabelled {
                try? store.addSpeakerSample(speakerID: suggested, segmentID: sibling.id, negative: true)
                try? store.updateSegmentSpeaker(segmentID: sibling.id, speakerID: nil, speakerLabel: nil, source: nil)
            }
        }
        try store.updateSegmentSpeaker(segmentID: segment.id, speakerID: nil, speakerLabel: nil, source: nil)
        let changes = try relink(day: segment.day)
        return Outcome(speakerID: nil, speakerName: nil, changes: changes)
    }

    /// Undoes the automatic part of a labelling: those sentences go back to how they were, and
    /// are remembered as not belonging to that speaker.
    public func undo(_ outcome: Outcome) throws {
        for change in outcome.changes {
            if let speakerID = change.speakerID {
                try store.addSpeakerSample(speakerID: speakerID, segmentID: change.segmentID, negative: true)
            }
            let before = change.previous
            try store.updateSegmentSpeaker(
                segmentID: change.segmentID, speakerID: before.speakerID, speakerLabel: before.speakerLabel,
                source: before.speakerSource, score: before.speakerScore
            )
        }
    }

    // MARK: - Matching

    /// Recomputes the automatic labels of one day and returns what changed.
    @discardableResult
    public func relink(day: String) throws -> [SpeakerChange] {
        let matcher = SpeakerMatcher(samples: try store.speakerSamples(), settings: settings)
        let names = Dictionary(uniqueKeysWithValues: try store.speakers().map { ($0.id, $0.name) })
        let dayChunks = (try? store.chunks(onDay: day)) ?? []
        var dualTrackChunkIDs: Set<Int64> = []
        for chunk in dayChunks {
            if chunk.deviceName.contains("系统") {
                stereoChunkCache[chunk.id] = true
                dualTrackChunkIDs.insert(chunk.id)
            } else if let cached = stereoChunkCache[chunk.id] {
                if cached { dualTrackChunkIDs.insert(chunk.id) }
            } else if chunk.audioState == .kept {
                let isStereo = ((try? AVAudioFile(forReading: chunk.fileURL))?.processingFormat.channelCount ?? 1) >= 2
                stereoChunkCache[chunk.id] = isStereo
                if isStereo { dualTrackChunkIDs.insert(chunk.id) }
            }
        }
        let allDaySegments = try store.segments(onDay: day, includeMerged: true)
        let metas = (try? store.voiceprintMetas(onDay: day)) ?? [:]
        let suppressedCrosstalk = DualTrackCrosstalkFilter.suppressedSegmentIDs(
            segments: allDaySegments,
            voiceprintMetas: metas,
            matcher: matcher,
            dualTrackChunkIDs: dualTrackChunkIDs
        )
        try? store.setDualTrackCrosstalkSuppression(onDay: day, suppressedIDs: suppressedCrosstalk)

        let changes = SpeakerPropagation.plan(
            segments: allDaySegments.filter { !suppressedCrosstalk.contains($0.id) },
            voiceprints: metas.mapValues(\.vector),
            matcher: matcher,
            dualTrackChunkIDs: dualTrackChunkIDs
        )
        try apply(changes, names: names)
        _ = try? store.reconcileOverlappingSegments(onDay: day)
        return changes
    }

    /// Recomputes every day, newest first. Returns how many sentences changed.
    @discardableResult
    public func relinkAll() throws -> Int {
        var total = 0
        for day in try store.segmentDays() {
            total += try relink(day: day).count
        }
        return total
    }

    private func apply(_ changes: [SpeakerChange], names: [String: String]) throws {
        try store.transaction {
            for change in changes {
                try store.updateSegmentSpeaker(
                    segmentID: change.segmentID, speakerID: change.speakerID,
                    speakerLabel: change.speakerID.flatMap { names[$0] }, source: change.source, score: change.score
                )
            }
        }
    }
}
