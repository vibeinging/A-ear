import Foundation

/// Speaker voiceprints: L2-normalised vectors compared by cosine similarity.
public enum Voiceprint {
    public static func encode(_ vector: [Float]) -> Data {
        vector.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// nil for an empty blob (a sentence too short to have a voiceprint).
    public static func decode(_ data: Data) -> [Float]? {
        guard !data.isEmpty, data.count % MemoryLayout<Float>.size == 0 else { return nil }
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    public static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0, na: Float = 0, nb: Float = 0
        for index in 0..<a.count {
            dot += a[index] * b[index]
            na += a[index] * a[index]
            nb += b[index] * b[index]
        }
        let norm = (na * nb).squareRoot()
        return norm > 0 ? dot / norm : 0
    }

    /// Up to `limit` vectors that are as different from each other as possible (farthest-point
    /// selection), so a speaker's samples cover the rooms and microphones they were heard in.
    public static func diverse(_ vectors: [[Float]], limit: Int) -> [Int] {
        guard vectors.count > limit, limit > 0 else { return Array(vectors.indices) }
        var chosen = [vectors.count - 1]  // the newest first
        var nearest = vectors.map { cosine($0, vectors[vectors.count - 1]) }
        while chosen.count < limit {
            guard let next = nearest.indices.filter({ !chosen.contains($0) }).min(by: { nearest[$0] < nearest[$1] }) else { break }
            chosen.append(next)
            for index in vectors.indices { nearest[index] = max(nearest[index], cosine(vectors[index], vectors[next])) }
        }
        return chosen.sorted()
    }
}

/// What the voice says about who spoke a sentence.
public enum SpeakerDecision: Equatable, Sendable {
    case auto(speakerID: String, score: Double)
    case suggested(speakerID: String, score: Double)
    case unknown
}

/// Compares a sentence's voiceprint with the samples of every known speaker.
public struct SpeakerMatcher: Sendable {
    public struct Settings: Sendable, Equatable {
        /// From here on, a match is labelled automatically…
        public var autoThreshold: Float
        /// …provided it beats the runner-up by this much.
        public var autoMargin: Float
        /// From here on, a match is offered as a suggestion.
        public var suggestThreshold: Float
        /// A speaker's score is the mean of its best `topK` samples.
        public var topK: Int
        /// Samples kept per speaker.
        public var maxSamples: Int
        /// A sentence this close to one the user said is *not* a speaker is not that speaker either.
        public var negativeThreshold: Float

        public init(
            autoThreshold: Float = 0.70, autoMargin: Float = 0.08, suggestThreshold: Float = 0.50,
            topK: Int = 3, maxSamples: Int = 20, negativeThreshold: Float = 0.85
        ) {
            self.autoThreshold = autoThreshold
            self.autoMargin = autoMargin
            self.suggestThreshold = suggestThreshold
            self.topK = topK
            self.maxSamples = maxSamples
            self.negativeThreshold = negativeThreshold
        }

        public static let standard = Settings()
    }

    public let settings: Settings
    private let positives: [String: [[Float]]]
    private let negatives: [String: [(segmentID: Int64, vector: [Float])]]

    public var speakerIDs: [String] { positives.keys.sorted() }

    public init(samples: [SpeakerSample], settings: Settings = .standard) {
        self.settings = settings
        var positives: [String: [[Float]]] = [:]
        var negatives: [String: [(Int64, [Float])]] = [:]
        for sample in samples {
            if sample.negative {
                negatives[sample.speakerID, default: []].append((sample.segmentID, sample.vector))
            } else {
                positives[sample.speakerID, default: []].append(sample.vector)
            }
        }
        self.positives = positives.mapValues { vectors in
            Voiceprint.diverse(vectors, limit: settings.maxSamples).map { vectors[$0] }
        }
        self.negatives = negatives.mapValues { $0.map { (segmentID: $0.0, vector: $0.1) } }
    }

    /// Score of every speaker for one voiceprint, best first.
    public func scores(for vector: [Float], segmentID: Int64? = nil) -> [(speakerID: String, score: Float)] {
        var result: [(String, Float)] = []
        for (speakerID, samples) in positives where !samples.isEmpty {
            if let excluded = negatives[speakerID], excluded.contains(where: {
                $0.segmentID == segmentID || Voiceprint.cosine($0.vector, vector) >= settings.negativeThreshold
            }) {
                continue
            }
            let similarities = samples.map { Voiceprint.cosine($0, vector) }.sorted(by: >)
            let best = similarities.prefix(max(1, settings.topK))
            result.append((speakerID, best.reduce(0, +) / Float(best.count)))
        }
        return result.sorted { $0.1 > $1.1 }.map { (speakerID: $0.0, score: $0.1) }
    }

    public func decide(_ vector: [Float], segmentID: Int64? = nil) -> SpeakerDecision {
        let ranked = scores(for: vector, segmentID: segmentID)
        guard let best = ranked.first else { return .unknown }
        let runnerUp = ranked.dropFirst().first?.score ?? 0
        if best.score >= settings.autoThreshold, best.score - runnerUp >= settings.autoMargin {
            return .auto(speakerID: best.speakerID, score: Double(best.score))
        }
        if best.score >= settings.suggestThreshold {
            return .suggested(speakerID: best.speakerID, score: Double(best.score))
        }
        return .unknown
    }
}

/// One change to a sentence's speaker that matching wants to make.
public struct SpeakerChange: Equatable, Sendable {
    public var segmentID: Int64
    public var speakerID: String?
    public var source: LabelSource?
    public var score: Double?
    /// What it was before, for undo.
    public var previous: SegmentRecord

    public init(segmentID: Int64, speakerID: String?, source: LabelSource?, score: Double?, previous: SegmentRecord) {
        self.segmentID = segmentID
        self.speakerID = speakerID
        self.source = source
        self.score = score
        self.previous = previous
    }
}

/// Works out the automatic labels of a set of sentences. Sentences labelled by hand are never
/// touched; automatic labels and suggestions are recomputed from scratch each time.
public enum SpeakerPropagation {
    /// A sentence without a voiceprint (too short) takes the speaker of its neighbours when both
    /// sides agree and they are this close in time.
    public static let neighbourGapMS: Int64 = 3_000

    public static func plan(
        segments: [SegmentRecord],
        voiceprints: [Int64: [Float]],
        matcher: SpeakerMatcher,
        dualTrackChunkIDs: Set<Int64> = []
    ) -> [SpeakerChange] {
        let ordered = segments.sorted { ($0.startMS, $0.id) < ($1.startMS, $1.id) }
        var target: [Int64: (String?, LabelSource?, Double?)] = [:]
        let inferredDualChunks = dualTrackChunkIDs.union(
            segments.filter { $0.speakerLabel == "对方" }.map(\.chunkID)
        )
        // Dual-track remote channel segments carry speakerLabel == "对方" without a speakerID;
        // preserve that attribution unless a non-self known contact positively matches.
        func isRemoteTrack(_ segment: SegmentRecord) -> Bool {
            segment.speakerLabel == "对方" && segment.speakerID == nil
        }
        // Dual-track local mic channel segments carry speakerID == "spk_self", speakerLabel == "我",
        // speakerSource == .auto without a matcher score; preserve that physical channel attribution.
        func isLocalDualTrack(_ segment: SegmentRecord) -> Bool {
            guard segment.speakerID == "spk_self",
                  segment.speakerLabel == "我",
                  segment.speakerSource == .auto else { return false }
            if inferredDualChunks.contains(segment.chunkID) { return true }
            return segment.speakerScore == nil && voiceprints[segment.id] != nil
        }

        // First pass: what each voice says.
        for segment in ordered where !segment.isManuallyLabelled && !isLocalDualTrack(segment) {
            guard let vector = voiceprints[segment.id] else { continue }
            switch matcher.decide(vector, segmentID: segment.id) {
            case .auto(let id, let score):
                if isRemoteTrack(segment) && id == "spk_self" { continue }
                target[segment.id] = (id, .auto, score)
            case .suggested(let id, let score):
                if isRemoteTrack(segment) { continue }
                target[segment.id] = (id, .suggested, score)
            case .unknown:
                if isRemoteTrack(segment) { continue }
                target[segment.id] = (nil, nil, nil)
            }
        }

        // Second pass: short sentences between two sentences of the same speaker.
        func speaker(of segment: SegmentRecord) -> String? {
            if segment.isManuallyLabelled { return segment.speakerID }
            if isLocalDualTrack(segment) { return "spk_self" }
            guard let (id, source, _) = target[segment.id], source == .auto else { return nil }
            return id
        }
        for (index, segment) in ordered.enumerated()
            where !segment.isManuallyLabelled && !isRemoteTrack(segment) && !isLocalDualTrack(segment) && voiceprints[segment.id] == nil {
            guard index > 0, index + 1 < ordered.count else { target[segment.id] = (nil, nil, nil); continue }
            let before = ordered[index - 1], after = ordered[index + 1]
            if segment.startMS - before.endMS <= neighbourGapMS, after.startMS - segment.endMS <= neighbourGapMS,
               let left = speaker(of: before), left == speaker(of: after) {
                target[segment.id] = (left, .auto, nil)
            } else {
                target[segment.id] = (nil, nil, nil)
            }
        }

        var changes: [SpeakerChange] = []
        for segment in ordered where !segment.isManuallyLabelled {
            if (isRemoteTrack(segment) || isLocalDualTrack(segment)) && target[segment.id] == nil { continue }
            let (id, source, score) = target[segment.id] ?? (nil, nil, nil)
            let unchanged = segment.speakerID == id && segment.speakerSource == source
                && abs((segment.speakerScore ?? -1) - (score ?? -1)) < 0.005
            if !unchanged {
                changes.append(SpeakerChange(segmentID: segment.id, speakerID: id, source: source, score: score, previous: segment))
            }
        }
        return changes
    }
}

/// Identifies Left-channel ("我" microphone track) segments inside dual-track stereo calls that
/// actually belong to nearby office colleagues or distant background chatter, combining enrolled
/// CAM++ voiceprints (`spk_self` vs others) with near-field loudness (RMS dBFS).
public enum DualTrackCrosstalkFilter {
    /// Minimum voiced duration required before making a voiceprint-based crosstalk decision;
    /// short backchannels ("嗯", "好", "对") are always preserved.
    public static let minimumSpeechMS: Int64 = 1_200

    public static func suppressedSegmentIDs(
        segments: [SegmentRecord],
        voiceprintMetas: [Int64: SegmentVoiceprintMeta],
        matcher: SpeakerMatcher,
        dualTrackChunkIDs: Set<Int64>
    ) -> Set<Int64> {
        guard !dualTrackChunkIDs.isEmpty,
              matcher.speakerIDs.contains("spk_self") else {
            return []
        }

        let leftAutoSegments = segments.filter { seg in
            dualTrackChunkIDs.contains(seg.chunkID)
                && !seg.isManuallyLabelled
                && seg.speakerID == "spk_self"
                && seg.speakerSource == .auto
        }
        guard !leftAutoSegments.isEmpty else { return [] }

        var suppressed: Set<Int64> = []
        let byChunk = Dictionary(grouping: leftAutoSegments, by: \.chunkID)

        for (_, chunkSegs) in byChunk {
            var evaluated: [(seg: SegmentRecord, meta: SegmentVoiceprintMeta, selfScore: Float, bestOtherScore: Float)] = []
            for seg in chunkSegs {
                guard let meta = voiceprintMetas[seg.id] else { continue }
                let scores = matcher.scores(for: meta.vector, segmentID: seg.id)
                let selfScore = scores.first(where: { $0.speakerID == "spk_self" })?.score ?? 0
                let bestOther = scores.first(where: { $0.speakerID != "spk_self" })?.score ?? 0
                evaluated.append((seg, meta, selfScore, bestOther))
            }
            guard !evaluated.isEmpty else { continue }

            // Establish the user's close-talk reference loudness in this chunk from segments
            // matching "我" (>= suggestThreshold).
            let confirmedSelfRMS = evaluated
                .filter { $0.selfScore >= matcher.settings.suggestThreshold }
                .compactMap { $0.meta.rmsDB }
                .sorted()
            let selfReferenceRMS: Float? = confirmedSelfRMS.isEmpty
                ? nil
                : confirmedSelfRMS[min(confirmedSelfRMS.count - 1, (confirmedSelfRMS.count * 3) / 4)]

            for item in evaluated where item.meta.speechMS >= minimumSpeechMS {
                // 1. Positively matches another enrolled/labelled colleague in the office.
                if item.bestOtherScore >= matcher.settings.autoThreshold,
                   item.bestOtherScore - item.selfScore >= matcher.settings.autoMargin {
                    suppressed.insert(item.seg.id)
                    continue
                }

                // 2. Clearly non-self voiceprint combined with distant/attenuated mic loudness.
                if let rms = item.meta.rmsDB {
                    if let refRMS = selfReferenceRMS {
                        if item.selfScore < 0.34 && rms <= refRMS - 8.0 {
                            suppressed.insert(item.seg.id)
                            continue
                        }
                    } else if item.selfScore < 0.30 && rms <= -30.0 {
                        // User stayed muted/silent throughout this chunk while distant office speech leaked in.
                        suppressed.insert(item.seg.id)
                        continue
                    }
                }

                // 3. Long (>= 1.8s) nearly-orthogonal stranger voiceprint that is not loud close-talk.
                if item.meta.speechMS >= 1_800, item.selfScore < 0.18 {
                    let ceilingDB = selfReferenceRMS.map { $0 - 4.0 } ?? -24.0
                    if (item.meta.rmsDB ?? -25.0) <= ceilingDB {
                        suppressed.insert(item.seg.id)
                    }
                }
            }
        }
        return suppressed
    }
}
