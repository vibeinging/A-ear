import Foundation

/// Logical recording source tier used to prioritize audio quality and label merged timelines.
public enum RecordingSourceTier: Int, Comparable, Codable, Sendable, Hashable {
    case watch = 1
    case iphone = 2
    case mac = 3

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var code: String {
        switch self {
        case .watch: return "watch"
        case .iphone: return "iphone"
        case .mac: return "mac"
        }
    }

    public var displayName: String {
        switch self {
        case .watch: return "Apple Watch"
        case .iphone: return "iPhone"
        case .mac: return "Mac"
        }
    }

    public static func classify(deviceName: String) -> RecordingSourceTier {
        let lower = deviceName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("watch") { return .watch }
        if lower == "iphone"
            || lower.hasPrefix("iphone ")
            || lower.hasPrefix("iphone（")
            || lower.hasPrefix("iphone(") {
            return .iphone
        }
        // Continuity microphones such as "Four 的 iPhone 麦克风" still belong to the Mac pipeline.
        return .mac
    }

    public static func parseCSV(_ csv: String?) -> [RecordingSourceTier] {
        guard let csv, !csv.isEmpty else { return [] }
        var seen: Set<RecordingSourceTier> = []
        for raw in csv.split(separator: ",") {
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "mac": seen.insert(.mac)
            case "iphone": seen.insert(.iphone)
            case "watch": seen.insert(.watch)
            default: break
            }
        }
        return seen.sorted { $0.rawValue > $1.rawValue }
    }

    public static func encodeCSV(_ tiers: some Sequence<RecordingSourceTier>) -> String {
        Set(tiers)
            .sorted { $0.rawValue > $1.rawValue }
            .map(\.code)
            .joined(separator: ",")
    }
}

/// Non-destructive, timestamp-aligned, content-optimizing merger across simultaneous recording
/// devices (Mac, iPhone, Apple Watch). Overlapping utterances are folded into the best source
/// while preserving non-overlapping segments, dual-track stereo channels, and speaker labels.
public enum TranscriptMerger {
    public struct Settings: Equatable, Sendable {
        public var maxClockSkewGapMS: Int64
        public var maxStartOffsetMS: Int64
        public var maxPairSpanMS: Int64
        public var minF1Similarity: Double
        public var minBigramForF1: Double
        public var minContainment: Double
        public var minBigramForContainment: Double
        public var completenessAdvantageRatio: Double
        public var completenessMinExtraChars: Int

        public static let standard = Settings()

        public init(
            maxClockSkewGapMS: Int64 = 2_500,
            maxStartOffsetMS: Int64 = 4_000,
            maxPairSpanMS: Int64 = 20_000,
            minF1Similarity: Double = 0.55,
            minBigramForF1: Double = 0.35,
            minContainment: Double = 0.72,
            minBigramForContainment: Double = 0.50,
            completenessAdvantageRatio: Double = 1.35,
            completenessMinExtraChars: Int = 4
        ) {
            self.maxClockSkewGapMS = maxClockSkewGapMS
            self.maxStartOffsetMS = maxStartOffsetMS
            self.maxPairSpanMS = maxPairSpanMS
            self.minF1Similarity = minF1Similarity
            self.minBigramForF1 = minBigramForF1
            self.minContainment = minContainment
            self.minBigramForContainment = minBigramForContainment
            self.completenessAdvantageRatio = completenessAdvantageRatio
            self.completenessMinExtraChars = completenessMinExtraChars
        }
    }

    public struct SpeakerInheritance: Equatable, Sendable {
        public var segmentID: Int64
        public var speakerID: String?
        public var speakerLabel: String?
        public var speakerSource: LabelSource?
        public var speakerScore: Double?

        public init(
            segmentID: Int64,
            speakerID: String?,
            speakerLabel: String?,
            speakerSource: LabelSource?,
            speakerScore: Double?
        ) {
            self.segmentID = segmentID
            self.speakerID = speakerID
            self.speakerLabel = speakerLabel
            self.speakerSource = speakerSource
            self.speakerScore = speakerScore
        }
    }

    public struct Plan: Equatable, Sendable {
        public var canonicalSegments: [SegmentRecord]
        public var mergedInto: [Int64: Int64]
        public var inheritedSpeakers: [SpeakerInheritance]
        public var mergedSourceTiers: [Int64: [RecordingSourceTier]]

        public var foldedCount: Int { mergedInto.count }

        public init(
            canonicalSegments: [SegmentRecord],
            mergedInto: [Int64: Int64],
            inheritedSpeakers: [SpeakerInheritance],
            mergedSourceTiers: [Int64: [RecordingSourceTier]]
        ) {
            self.canonicalSegments = canonicalSegments
            self.mergedInto = mergedInto
            self.inheritedSpeakers = inheritedSpeakers
            self.mergedSourceTiers = mergedSourceTiers
        }
    }

    /// Computes total covered recording duration across chunks by merging overlapping intervals
    /// so simultaneous Mac + Watch/iPhone recording is never double-counted.
    public static func mergedDurationMS(of chunks: [ChunkRecord]) -> Int64 {
        var intervals: [(Int64, Int64)] = []
        intervals.reserveCapacity(chunks.count)
        for chunk in chunks where chunk.durationMS > 0 {
            intervals.append((chunk.startMS, chunk.startMS + chunk.durationMS))
        }
        guard !intervals.isEmpty else { return 0 }
        intervals.sort { ($0.0, $0.1) < ($1.0, $1.1) }

        var total: Int64 = 0
        var curStart = intervals[0].0
        var curEnd = intervals[0].1
        for (s, e) in intervals.dropFirst() {
            if s <= curEnd {
                curEnd = max(curEnd, e)
            } else {
                total += (curEnd - curStart)
                curStart = s
                curEnd = e
            }
        }
        total += (curEnd - curStart)
        return total
    }

    public static func merge(
        _ segments: [SegmentRecord],
        chunks: [ChunkRecord],
        settings: Settings = .standard
    ) -> [SegmentRecord] {
        plan(segments: segments, chunks: chunks, settings: settings).canonicalSegments
    }

    public static func plan(
        segments: [SegmentRecord],
        chunks: [ChunkRecord],
        settings: Settings = .standard,
        callEventTimesMS: [Int64] = []
    ) -> Plan {
        guard !segments.isEmpty else {
            return Plan(canonicalSegments: [], mergedInto: [:], inheritedSpeakers: [], mergedSourceTiers: [:])
        }

        let chunkMap = Dictionary(uniqueKeysWithValues: chunks.map { ($0.id, $0) })
        let sorted = segments.sorted {
            ($0.startMS, $0.endMS, $0.id) < ($1.startMS, $1.endMS, $1.id)
        }
        let localMeetingChunkIDs = ConversationGrouper.inferCallChunkIDs(
            segments: sorted,
            chunks: chunks,
            callEventTimesMS: callEventTimesMS
        )

        let entries: [Entry] = sorted.map { seg in
            let chunk = chunkMap[seg.chunkID]
            let deviceName = chunk?.deviceName ?? ""
            let tier = RecordingSourceTier.classify(deviceName: deviceName)
            let isLocalMeeting = localMeetingChunkIDs.contains(seg.chunkID)
            let spoken = TranscriptText.spokenText(seg.text).lowercased()
            return Entry(
                segment: seg,
                tier: tier,
                isLocalMeeting: isLocalMeeting,
                deviceName: deviceName,
                chunkStartMS: chunk?.startMS,
                chunkEndMS: chunk.map { $0.startMS + max($0.durationMS, 0) },
                spokenChars: Array(spoken),
                spokenText: spoken
            )
        }

        let n = entries.count
        var uf = DisjointSet(count: n)
        var adjacency: [[Int]] = Array(repeating: [], count: n)

        for i in 0..<n {
            let entryI = entries[i]
            let limitMS = entryI.segment.endMS + settings.maxClockSkewGapMS
            for j in (i + 1)..<n {
                let entryJ = entries[j]
                if entryJ.segment.startMS > limitMS {
                    break
                }
                // Never merge segments from the same chunk (preserves dual-track stereo channels).
                if entryI.segment.chunkID == entryJ.segment.chunkID {
                    continue
                }
                // Sequential non-overlapping chunks from the same source tier must never cross-merge.
                if entryI.tier == entryJ.tier && !chunksOverlap(entryI, entryJ) {
                    continue
                }
                // Never merge utterances manually assigned to different speakers.
                if entryI.segment.isManuallyLabelled,
                   entryJ.segment.isManuallyLabelled,
                   entryI.segment.speakerID != entryJ.segment.speakerID {
                    continue
                }
                if areSameUtterance(entryI, entryJ, settings: settings) {
                    uf.union(i, j)
                    adjacency[i].append(j)
                    adjacency[j].append(i)
                }
            }
        }

        var componentsByRoot: [Int: [Int]] = [:]
        var orderedRoots: [Int] = []
        for idx in 0..<n {
            let root = uf.find(idx)
            if componentsByRoot[root] == nil {
                orderedRoots.append(root)
            }
            componentsByRoot[root, default: []].append(idx)
        }

        var canonicalSegments: [SegmentRecord] = []
        canonicalSegments.reserveCapacity(n)
        var mergedInto: [Int64: Int64] = [:]
        var inheritedSpeakers: [SpeakerInheritance] = []
        var mergedSourceTiers: [Int64: [RecordingSourceTier]] = [:]

        for root in orderedRoots {
            guard let comp = componentsByRoot[root] else { continue }
            if comp.count == 1 {
                var seg = entries[comp[0]].segment
                seg.mergedIntoID = nil
                seg.mergedSources = nil
                canonicalSegments.append(seg)
                continue
            }

            let tracks = buildTracks(for: comp, entries: entries)
            guard tracks.count > 1 else {
                for idx in comp {
                    var seg = entries[idx].segment
                    seg.mergedIntoID = nil
                    seg.mergedSources = nil
                    canonicalSegments.append(seg)
                }
                continue
            }

            let winnerTrack = chooseWinnerTrack(tracks, entries: entries, settings: settings)
            let winnerSet = Set(winnerTrack.indices)
            var foldedByWinner: [Int: [Int]] = [:]
            var tiersByWinner: [Int: Set<RecordingSourceTier>] = [:]
            for w in winnerTrack.indices {
                tiersByWinner[w] = [entries[w].tier]
            }

            for track in tracks where track.key != winnerTrack.key {
                for loserIdx in track.indices {
                    let neighborWinners = adjacency[loserIdx].filter { winnerSet.contains($0) }
                    let candidates = neighborWinners.isEmpty ? winnerTrack.indices : neighborWinners
                    let bestWinner = bestMatch(for: loserIdx, among: candidates, entries: entries)
                    foldedByWinner[bestWinner, default: []].append(loserIdx)
                    tiersByWinner[bestWinner, default: [entries[bestWinner].tier]].insert(entries[loserIdx].tier)

                    let loserID = entries[loserIdx].segment.id
                    let winnerID = entries[bestWinner].segment.id
                    if loserID > 0 && winnerID > 0 {
                        mergedInto[loserID] = winnerID
                    }
                }
            }

            for winnerIdx in winnerTrack.indices {
                var seg = entries[winnerIdx].segment
                seg.mergedIntoID = nil

                let tiers = (tiersByWinner[winnerIdx] ?? [entries[winnerIdx].tier])
                    .sorted { $0.rawValue > $1.rawValue }
                if tiers.count >= 2 {
                    seg.mergedSources = RecordingSourceTier.encodeCSV(tiers)
                    if seg.id > 0 {
                        mergedSourceTiers[seg.id] = tiers
                    }
                } else {
                    seg.mergedSources = nil
                }

                if seg.displaySpeaker == nil {
                    let donors = (foldedByWinner[winnerIdx] ?? []).compactMap { idx -> Entry? in
                        let candidate = entries[idx]
                        return candidate.segment.displaySpeaker != nil ? candidate : nil
                    }
                    if let bestDonor = donors.max(by: { isBetterSpeakerDonor($0, $1) }) {
                        seg.speakerID = bestDonor.segment.speakerID
                        seg.speakerLabel = bestDonor.segment.speakerLabel
                        seg.speakerSource = .auto
                        seg.speakerScore = bestDonor.segment.speakerScore
                        if seg.id > 0 {
                            inheritedSpeakers.append(SpeakerInheritance(
                                segmentID: seg.id,
                                speakerID: seg.speakerID,
                                speakerLabel: seg.speakerLabel,
                                speakerSource: .auto,
                                speakerScore: seg.speakerScore
                            ))
                        }
                    }
                }

                canonicalSegments.append(seg)
            }
        }

        // When a local call/meeting overlaps in time with ambient recordings (e.g. Watch/iPhone
        // background audio or stray mono ambient mic), suppress colliding unmatched ambient chatter
        // so the local meeting remains clean and unsplit.
        if !localMeetingChunkIDs.isEmpty {
            let meetingSegs = canonicalSegments.filter { localMeetingChunkIDs.contains($0.chunkID) }
            if !meetingSegs.isEmpty {
                var activeMeetingSpans: [(startMS: Int64, endMS: Int64)] = []
                let byChunk = Dictionary(grouping: meetingSegs, by: \.chunkID)
                for (chunkID, segs) in byChunk {
                    let minSeg = segs.map(\.startMS).min() ?? 0
                    let maxSeg = segs.map(\.endMS).max() ?? minSeg
                    if let chunk = chunkMap[chunkID], chunk.durationMS > 0 {
                        activeMeetingSpans.append((
                            startMS: min(chunk.startMS, minSeg),
                            endMS: max(chunk.startMS + chunk.durationMS, maxSeg)
                        ))
                    } else {
                        activeMeetingSpans.append((startMS: minSeg, endMS: maxSeg))
                    }
                }

                canonicalSegments.removeAll { seg in
                    guard !localMeetingChunkIDs.contains(seg.chunkID), !seg.isManuallyLabelled else {
                        return false
                    }
                    let dur = max(Int64(1), seg.endMS - seg.startMS)
                    let mid = (seg.startMS + seg.endMS) / 2
                    let collides = activeMeetingSpans.contains { span in
                        if mid >= span.startMS && mid <= span.endMS { return true }
                        let overlap = min(seg.endMS, span.endMS) - max(seg.startMS, span.startMS)
                        return overlap > 0 && Double(overlap) / Double(dur) >= 0.50
                    }
                    guard collides else { return false }

                    if seg.id > 0,
                       let nearest = meetingSegs.min(by: {
                           temporalDistance(seg, $0) < temporalDistance(seg, $1)
                       }),
                       nearest.id > 0 {
                        mergedInto[seg.id] = nearest.id
                    }
                    return true
                }
            }
        }

        canonicalSegments.sort {
            ($0.startMS, $0.endMS, $0.id) < ($1.startMS, $1.endMS, $1.id)
        }

        return Plan(
            canonicalSegments: canonicalSegments,
            mergedInto: mergedInto,
            inheritedSpeakers: inheritedSpeakers,
            mergedSourceTiers: mergedSourceTiers
        )
    }

    // MARK: - Internals

    private struct Entry {
        var segment: SegmentRecord
        var tier: RecordingSourceTier
        var isLocalMeeting: Bool
        var deviceName: String
        var chunkStartMS: Int64?
        var chunkEndMS: Int64?
        var spokenChars: [Character]
        var spokenText: String
    }

    private enum TrackKey: Hashable {
        case device(tier: RecordingSourceTier, name: String, isLocalMeeting: Bool)
        case chunk(Int64)
    }

    private struct Track {
        var key: TrackKey
        var indices: [Int]
        var hasManualSpeaker: Bool
        var hasLocalMeeting: Bool
        var maxTier: RecordingSourceTier
        var totalSpokenChars: Int
        var hasSettledSpeaker: Bool
        var punctuationCount: Int
        var minSegmentID: Int64
    }

    private struct Bigram: Hashable {
        var first: Character
        var second: Character
    }

    private struct DisjointSet {
        private var parent: [Int]

        init(count: Int) {
            self.parent = Array(0..<count)
        }

        mutating func find(_ x: Int) -> Int {
            var root = x
            while parent[root] != root {
                root = parent[root]
            }
            var curr = x
            while parent[curr] != root {
                let next = parent[curr]
                parent[curr] = root
                curr = next
            }
            return root
        }

        mutating func union(_ a: Int, _ b: Int) {
            let ra = find(a)
            let rb = find(b)
            if ra != rb {
                parent[rb] = ra
            }
        }
    }

    private static func chunksOverlap(_ a: Entry, _ b: Entry) -> Bool {
        guard let sA = a.chunkStartMS, let eA = a.chunkEndMS,
              let sB = b.chunkStartMS, let eB = b.chunkEndMS else {
            return false
        }
        return min(eA, eB) > max(sA, sB)
    }

    private static func areSameUtterance(_ a: Entry, _ b: Entry, settings: Settings) -> Bool {
        let startA = a.segment.startMS
        let endA = a.segment.endMS
        let startB = b.segment.startMS
        let endB = b.segment.endMS

        let overlapMS = max(Int64(0), min(endA, endB) - max(startA, startB))
        let gapMS = max(Int64(0), max(startA, startB) - min(endA, endB))
        let minDur = max(Int64(1), min(endA - startA, endB - startB))
        let overlapRatio = Double(overlapMS) / Double(minDur)
        let startDiffMS = abs(startA - startB)

        guard overlapMS > 0 || (gapMS <= settings.maxClockSkewGapMS && startDiffMS <= settings.maxStartOffsetMS) else {
            return false
        }
        guard overlapMS > 0 || startDiffMS <= settings.maxPairSpanMS else {
            return false
        }

        let charsA = a.spokenChars
        let charsB = b.spokenChars
        guard !charsA.isEmpty, !charsB.isEmpty else { return false }
        let minLen = min(charsA.count, charsB.count)

        if minLen <= 3 {
            if a.spokenText == b.spokenText {
                return overlapMS > 0 || gapMS <= 1_500
            }
            if minLen >= 2 && overlapMS > 0 && overlapRatio >= 0.50 {
                let (shortEntry, longEntry) = charsA.count <= charsB.count ? (a, b) : (b, a)
                guard longEntry.spokenText.contains(shortEntry.spokenText) else { return false }
                if longEntry.spokenChars.count <= 10 { return true }
                if longEntry.spokenText.hasPrefix(shortEntry.spokenText),
                   abs(shortEntry.segment.startMS - longEntry.segment.startMS) <= 1_500 {
                    return true
                }
                if longEntry.spokenText.hasSuffix(shortEntry.spokenText),
                   abs(shortEntry.segment.endMS - longEntry.segment.endMS) <= 1_500 {
                    return true
                }
            }
            return false
        }

        let lcs = lcsLength(charsA, charsB)
        let f1 = Double(2 * lcs) / Double(charsA.count + charsB.count)
        let containment = Double(lcs) / Double(minLen)
        let (shorterChars, longerChars) = charsA.count <= charsB.count ? (charsA, charsB) : (charsB, charsA)
        let bigram = bigramContainmentRatio(shorter: shorterChars, longer: longerChars)

        if f1 >= settings.minF1Similarity && bigram >= settings.minBigramForF1 {
            return true
        }
        if containment >= settings.minContainment
            && bigram >= settings.minBigramForContainment
            && (overlapRatio >= 0.30 || gapMS <= 1_500) {
            return true
        }
        if f1 >= 0.65 && overlapRatio >= 0.50 && bigram >= 0.20 {
            return true
        }
        return false
    }

    private static func buildTracks(for component: [Int], entries: [Entry]) -> [Track] {
        var grouped: [TrackKey: [Int]] = [:]
        for idx in component {
            let entry = entries[idx]
            let key = TrackKey.device(
                tier: entry.tier,
                name: entry.deviceName.lowercased(),
                isLocalMeeting: entry.isLocalMeeting
            )
            grouped[key, default: []].append(idx)
        }
        if grouped.count <= 1 {
            grouped.removeAll(keepingCapacity: true)
            for idx in component {
                grouped[.chunk(entries[idx].segment.chunkID), default: []].append(idx)
            }
        }
        return grouped.map { key, rawIndices in
            let indices = rawIndices.sorted {
                let a = entries[$0].segment
                let b = entries[$1].segment
                return (a.startMS, a.endMS, a.id) < (b.startMS, b.endMS, b.id)
            }
            let hasManual = indices.contains { entries[$0].segment.isManuallyLabelled }
            let hasMeeting = indices.contains { entries[$0].isLocalMeeting }
            let maxTier = indices.map { entries[$0].tier }.max() ?? .mac
            let totalSpoken = indices.reduce(0) { $0 + entries[$1].spokenChars.count }
            let hasSettled = indices.contains { entries[$0].segment.displaySpeaker != nil }
            let punctuation = indices.reduce(0) { $0 + countPunctuation(entries[$1].segment.text) }
            let minID = indices.map { entries[$0].segment.id }.min() ?? 0
            return Track(
                key: key,
                indices: indices,
                hasManualSpeaker: hasManual,
                hasLocalMeeting: hasMeeting,
                maxTier: maxTier,
                totalSpokenChars: totalSpoken,
                hasSettledSpeaker: hasSettled,
                punctuationCount: punctuation,
                minSegmentID: minID
            )
        }
    }

    private static func chooseWinnerTrack(
        _ tracks: [Track],
        entries: [Entry],
        settings: Settings
    ) -> Track {
        let sorted = tracks.sorted { lhs, rhs in
            if lhs.hasManualSpeaker != rhs.hasManualSpeaker {
                return lhs.hasManualSpeaker
            }
            let lKey = (
                lhs.hasLocalMeeting ? 1 : 0,
                lhs.maxTier.rawValue,
                lhs.totalSpokenChars,
                lhs.hasSettledSpeaker ? 1 : 0,
                lhs.punctuationCount,
                -lhs.minSegmentID
            )
            let rKey = (
                rhs.hasLocalMeeting ? 1 : 0,
                rhs.maxTier.rawValue,
                rhs.totalSpokenChars,
                rhs.hasSettledSpeaker ? 1 : 0,
                rhs.punctuationCount,
                -rhs.minSegmentID
            )
            return lKey > rKey
        }
        let leader = sorted[0]
        let leaderChars = leader.indices.flatMap { entries[$0].spokenChars }
        let leaderLen = max(leaderChars.count, 1)

        var bestChallenger: Track?
        for challenger in sorted.dropFirst() {
            if leader.hasManualSpeaker && !challenger.hasManualSpeaker {
                continue
            }
            // Local meeting audio always takes precedence over colliding ambient audio.
            if leader.hasLocalMeeting && !challenger.hasLocalMeeting {
                continue
            }
            guard challenger.totalSpokenChars >= leader.totalSpokenChars + settings.completenessMinExtraChars,
                  Double(challenger.totalSpokenChars) >= Double(max(leader.totalSpokenChars, 1)) * settings.completenessAdvantageRatio else {
                continue
            }
            let challengerChars = challenger.indices.flatMap { entries[$0].spokenChars }
            let lcs = lcsLength(leaderChars, challengerChars)
            guard Double(lcs) / Double(leaderLen) >= 0.65 else {
                continue
            }
            if let current = bestChallenger {
                let cKey = (challenger.totalSpokenChars, challenger.maxTier.rawValue, -challenger.minSegmentID)
                let curKey = (current.totalSpokenChars, current.maxTier.rawValue, -current.minSegmentID)
                if cKey > curKey {
                    bestChallenger = challenger
                }
            } else {
                bestChallenger = challenger
            }
        }
        return bestChallenger ?? leader
    }

    private static func temporalDistance(_ a: SegmentRecord, _ b: SegmentRecord) -> Int64 {
        if a.endMS < b.startMS { return b.startMS - a.endMS }
        if b.endMS < a.startMS { return a.startMS - b.endMS }
        return 0
    }

    private static func bestMatch(for loserIdx: Int, among candidates: [Int], entries: [Entry]) -> Int {
        let loser = entries[loserIdx]
        var best = candidates[0]
        var bestScore: (Int64, Double, Int64, Int) = (-1, -1, Int64.min, Int.min)

        for w in candidates {
            let winner = entries[w]
            let overlap = max(Int64(0), min(loser.segment.endMS, winner.segment.endMS) - max(loser.segment.startMS, winner.segment.startMS))
            let minLen = max(1, min(loser.spokenChars.count, winner.spokenChars.count))
            let containment = Double(lcsLength(loser.spokenChars, winner.spokenChars)) / Double(minLen)
            let startDist = abs(loser.segment.startMS - winner.segment.startMS)
            let score = (overlap, containment, -startDist, -w)
            if score > bestScore {
                bestScore = score
                best = w
            }
        }
        return best
    }

    private static func isBetterSpeakerDonor(_ lhs: Entry, _ rhs: Entry) -> Bool {
        let lKey = (
            lhs.segment.isManuallyLabelled ? 1 : 0,
            lhs.segment.speakerScore ?? 0,
            lhs.tier.rawValue,
            -lhs.segment.id
        )
        let rKey = (
            rhs.segment.isManuallyLabelled ? 1 : 0,
            rhs.segment.speakerScore ?? 0,
            rhs.tier.rawValue,
            -rhs.segment.id
        )
        return lKey < rKey
    }

    private static func countPunctuation(_ text: String) -> Int {
        var count = 0
        for scalar in text.unicodeScalars where !scalar.properties.isWhitespace {
            switch scalar.properties.generalCategory {
            case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
                 .initialPunctuation, .finalPunctuation, .otherPunctuation:
                count += 1
            default:
                break
            }
        }
        return count
    }

    private static func bigramContainmentRatio(shorter: [Character], longer: [Character]) -> Double {
        guard shorter.count >= 2, longer.count >= 2 else { return 0 }
        var counts: [Bigram: Int] = [:]
        counts.reserveCapacity(longer.count - 1)
        for i in 0..<(longer.count - 1) {
            let bg = Bigram(first: longer[i], second: longer[i + 1])
            counts[bg, default: 0] += 1
        }
        var matches = 0
        for i in 0..<(shorter.count - 1) {
            let bg = Bigram(first: shorter[i], second: shorter[i + 1])
            if let remaining = counts[bg], remaining > 0 {
                matches += 1
                counts[bg] = remaining - 1
            }
        }
        return Double(matches) / Double(shorter.count - 1)
    }

    private static func lcsLength(_ a: [Character], _ b: [Character]) -> Int {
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
}
