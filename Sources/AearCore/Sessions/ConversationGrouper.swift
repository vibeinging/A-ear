import Foundation

/// A scheduled or detected context boundary (such as a local calendar meeting) used to keep
/// sentences inside the same occasion together and split back-to-back occasions cleanly.
public struct ConversationContextWindow: Equatable, Sendable {
    public var id: String
    public var startMS: Int64
    public var endMS: Int64

    public init(id: String, startMS: Int64, endMS: Int64) {
        self.id = id
        self.startMS = startMS
        self.endMS = endMS
    }

    public func contains(_ timestampMS: Int64) -> Bool {
        timestampMS >= startMS && timestampMS <= endMS
    }
}

/// A run of talking: sentences close enough together to read as one occasion.
public struct Conversation: Equatable, Sendable, Identifiable {
    public var startMS: Int64
    public var endMS: Int64
    public var segments: [SegmentRecord]

    public init(startMS: Int64, endMS: Int64, segments: [SegmentRecord]) {
        self.startMS = startMS
        self.endMS = endMS
        self.segments = segments
    }

    public var id: Int64 { startMS }

    public var durationMS: Int64 { endMS - startMS }

    /// Total non-whitespace character count across all sentences in this conversation.
    public var characterCount: Int {
        segments.reduce(0) { partial, seg in
            partial + seg.displayText.trimmingCharacters(in: .whitespacesAndNewlines).count
        }
    }

    /// Whether this conversation includes dual-track call/meeting audio ("对方" or stereo local mic).
    public var isDualTrackCall: Bool {
        if segments.contains(where: { $0.speakerLabel == "对方" }) { return true }
        let hasScored = segments.contains { $0.speakerScore != nil }
        let unscoredAutoSelfCount = segments.filter {
            $0.speakerID == "spk_self" && $0.speakerLabel == "我" && $0.speakerSource == .auto && $0.speakerScore == nil
        }.count
        return !hasScored && unscoredAutoSelfCount >= 2
    }

    /// Whether this conversation is a short/ambient snippet that should be collapsed in the timeline
    /// sidebar instead of competing with substantive calls and meetings.
    public func isNoiseSnippet(
        hasSummary: Bool,
        hasMeeting: Bool,
        hasNotes: Bool,
        isAmbientBystander: Bool,
        isLocalCallOrMeeting: Bool = false
    ) -> Bool {
        if hasSummary || hasMeeting || hasNotes || isDualTrackCall {
            return false
        }
        if isLocalCallOrMeeting {
            // Substantive local calls/meetings (even mono fallback) always win over ambient noise;
            // only 1-2 word accidental dial tests (< 10 chars) stay tucked in snippets.
            return segments.count <= 2 && characterCount < 10
        }
        if isAmbientBystander {
            return true
        }
        return segments.count <= 3 && characterCount < 25
    }
}

public enum ConversationGrouper {
    /// Silence at least this long between two sentences starts a new conversation.
    public static let defaultGapMS: Int64 = 5 * 60_000
    /// Shorter gap threshold when switching between Mac and Watch/iPhone recording sources.
    public static let deviceSwitchGapMS: Int64 = 2 * 60_000
    /// Minimum silence after a calendar meeting or call ends before auto-summarizing.
    public static let postMeetingGraceMS: Int64 = 30_000
    /// Minimum sentences or characters for an unscheduled offline conversation to auto-summarize.
    public static let minOfflineAutoSummarySentences = 10
    public static let minOfflineAutoSummaryCharacters = 150
    public static let minMeetingAutoSummarySentences = 4

    private static let meetingContextMarkers: [String] = [
        "腾讯会议", "飞书会议", "微信通话", "企业微信", "FaceTime",
        "Zoom", "Teams", "钉钉", "QQ 通话", "Slack", "Discord",
        "通话/会议", "线上讲座"
    ]

    /// Returns true when a chunk's recorded `deviceName` carries a local call/meeting marker
    /// (dual-track `+ 系统音频`, `TRTC Audio Device`, or `· <MeetingApp>`).
    public static func isLocalMeetingDeviceName(_ deviceName: String) -> Bool {
        if deviceName.contains("系统") || deviceName.contains("TRTC Audio Device") {
            return true
        }
        guard let range = deviceName.range(of: " · ", options: .backwards) else {
            return false
        }
        let suffix = String(deviceName[range.upperBound...])
        return meetingContextMarkers.contains { suffix.contains($0) }
    }

    /// Identifies chunk IDs recorded in local call/meeting/webinar mode from chunk metadata,
    /// channel-attributed segments, and optional call-detection event timestamps, so a 5-minute
    /// solo-speaker chunk inside a long meeting never falsely splits or degrades into ambient noise.
    public static func inferCallChunkIDs(
        segments: [SegmentRecord],
        chunks: [ChunkRecord] = [],
        callEventTimesMS: [Int64] = []
    ) -> Set<Int64> {
        var ids = Set(chunks.filter { isLocalMeetingDeviceName($0.deviceName) }.map(\.id))

        if !callEventTimesMS.isEmpty, !chunks.isEmpty {
            let localChunks = chunks
                .filter { $0.origin == .recorded }
                .sorted { $0.startMS < $1.startMS }
            var idx = 0
            while idx < localChunks.count {
                let first = localChunks[idx]
                let triggeredByCall = callEventTimesMS.contains { eventMS in
                    first.startMS >= eventMS - 2_000 && first.startMS <= eventMS + 15_000
                }
                if triggeredByCall {
                    ids.insert(first.id)
                    var prevEnd = first.startMS + max(first.durationMS, 0)
                    var nextIdx = idx + 1
                    while nextIdx < localChunks.count {
                        let candidate = localChunks[nextIdx]
                        // Contiguous 5-minute chunks sealed back-to-back within the same active call.
                        if candidate.startMS <= prevEnd + 5_000 {
                            ids.insert(candidate.id)
                            prevEnd = max(prevEnd, candidate.startMS + max(candidate.durationMS, 0))
                            nextIdx += 1
                        } else {
                            break
                        }
                    }
                    idx = nextIdx
                } else {
                    idx += 1
                }
            }
        }

        var unscoredAutoSelfByChunk: [Int64: Int] = [:]
        var scoredChunks: Set<Int64> = []

        for seg in segments {
            if seg.speakerLabel == "对方" {
                ids.insert(seg.chunkID)
            }
            if seg.speakerScore != nil {
                scoredChunks.insert(seg.chunkID)
            } else if seg.speakerID == "spk_self", seg.speakerLabel == "我", seg.speakerSource == .auto {
                unscoredAutoSelfByChunk[seg.chunkID, default: 0] += 1
            }
        }
        for (chunkID, count) in unscoredAutoSelfByChunk where count >= 2 && !scoredChunks.contains(chunkID) {
            ids.insert(chunkID)
        }
        return ids
    }

    /// Groups sentences into occasions using multi-signal boundaries:
    /// 1. Calendar/context windows (forces split across back-to-back meetings, preserves pauses inside one meeting).
    /// 2. Dual-track call/meeting chunks (entering or hanging up a call splits the occasion; if an
    ///    ambient segment collides inside an active call's time span, the call context takes priority).
    /// 3. Time gap fallback (5 min default; 2 min if switching between Mac and mobile/Watch origin).
    public static func group(
        _ segments: [SegmentRecord],
        gapMS: Int64 = defaultGapMS,
        windows: [ConversationContextWindow] = [],
        callChunkIDs: Set<Int64>? = nil,
        chunkOrigins: [Int64: ChunkOrigin] = [:]
    ) -> [Conversation] {
        let sorted = segments.sorted {
            if $0.startMS != $1.startMS { return $0.startMS < $1.startMS }
            return $0.id < $1.id
        }
        let detectedCallChunks = callChunkIDs ?? inferCallChunkIDs(segments: sorted)
        let callSpans = mergedCallTimeSpans(for: sorted, callChunkIDs: detectedCallChunks)

        func isInsideCallContext(_ seg: SegmentRecord) -> Bool {
            if detectedCallChunks.contains(seg.chunkID) { return true }
            let mid = (seg.startMS + seg.endMS) / 2
            return callSpans.contains { mid >= $0.startMS && mid <= $0.endMS }
        }

        var conversations: [Conversation] = []
        for segment in sorted {
            guard var last = conversations.last, let prev = last.segments.last else {
                conversations.append(Conversation(startMS: segment.startMS, endMS: segment.endMS, segments: [segment]))
                continue
            }

            let prevWindow = matchingWindow(for: prev.startMS, in: windows)
            let currWindow = matchingWindow(for: segment.startMS, in: windows)

            let shouldSplit: Bool
            if prevWindow?.id != currWindow?.id {
                // Crossing into, out of, or between distinct scheduled meetings.
                shouldSplit = true
            } else if prevWindow != nil {
                // Both sentences fall inside the exact same scheduled meeting; keep together even across silences.
                shouldSplit = false
            } else {
                let prevInCall = isInsideCallContext(prev)
                let currInCall = isInsideCallContext(segment)
                if prevInCall != currInCall {
                    shouldSplit = true
                } else {
                    let prevOrigin = chunkOrigins[prev.chunkID]
                    let currOrigin = chunkOrigins[segment.chunkID]
                    let switchedDevice = !currInCall && prevOrigin != nil && currOrigin != nil && prevOrigin != currOrigin
                    let effectiveGap = switchedDevice ? min(gapMS, deviceSwitchGapMS) : gapMS
                    shouldSplit = (segment.startMS - last.endMS) >= effectiveGap
                }
            }

            if shouldSplit {
                conversations.append(Conversation(startMS: segment.startMS, endMS: segment.endMS, segments: [segment]))
            } else {
                last.endMS = max(last.endMS, segment.endMS)
                last.segments.append(segment)
                conversations[conversations.count - 1] = last
            }
        }
        return conversations
    }

    private static func mergedCallTimeSpans(
        for sortedSegments: [SegmentRecord],
        callChunkIDs: Set<Int64>
    ) -> [(startMS: Int64, endMS: Int64)] {
        guard !callChunkIDs.isEmpty else { return [] }
        var raw: [(Int64, Int64)] = []
        for seg in sortedSegments where callChunkIDs.contains(seg.chunkID) {
            raw.append((seg.startMS, max(seg.endMS, seg.startMS)))
        }
        guard !raw.isEmpty else { return [] }
        raw.sort { $0.0 < $1.0 }
        var merged: [(startMS: Int64, endMS: Int64)] = [(raw[0].0, raw[0].1)]
        for item in raw.dropFirst() {
            let lastIdx = merged.count - 1
            // Bridge pauses within the same continuous call conversation (< defaultGapMS).
            if item.0 <= merged[lastIdx].endMS + defaultGapMS {
                merged[lastIdx].endMS = max(merged[lastIdx].endMS, item.1)
            } else {
                merged.append((item.0, item.1))
            }
        }
        return merged
    }

    /// Returns whether `conversation` has finished (settled) and carries enough substance
    /// to justify a single automatic LLM summary call.
    ///
    /// When `requireSelfParticipation` is true (i.e. the user has enrolled their own voiceprint),
    /// unscheduled offline conversations where the user never spoke are treated as background
    /// chatter from nearby groups and skipped from automatic summarization / todo extraction.
    public static func isReadyForAutoSummary(
        _ conversation: Conversation,
        nowMS: Int64,
        windows: [ConversationContextWindow] = [],
        callChunkIDs: Set<Int64>? = nil,
        isCallCurrentlyActive: Bool = false,
        requireSelfParticipation: Bool = false,
        selfSpeakerID: String? = nil
    ) -> Bool {
        guard !conversation.segments.isEmpty else { return false }

        let detectedCallChunks = callChunkIDs ?? inferCallChunkIDs(segments: conversation.segments)
        let isCall = conversation.segments.contains { detectedCallChunks.contains($0.chunkID) }
        let matchedWindow = matchingWindow(for: conversation, in: windows)

        // 0. Open-office bystander gate: if user enrolled their voiceprint, skip ambient chatter
        // from neighboring groups where "我" never spoke (calls & calendar meetings always pass).
        if requireSelfParticipation && !isCall && matchedWindow == nil {
            let userSpoke = conversation.segments.contains { seg in
                if let selfSpeakerID, seg.speakerID == selfSpeakerID { return true }
                return seg.displaySpeaker == "我"
            }
            guard userSpoke else { return false }
        }

        // 1. Substance gate: avoid wasting LLM calls on 3-sentence small talk.
        let isSubstantive: Bool
        if isCall || matchedWindow != nil {
            isSubstantive = conversation.segments.count >= minMeetingAutoSummarySentences
        } else {
            isSubstantive = conversation.segments.count >= minOfflineAutoSummarySentences
                || conversation.characterCount >= minOfflineAutoSummaryCharacters
        }
        guard isSubstantive else { return false }

        // 2. Settlement gate: wait until the occasion has clearly ended.
        let quietMS = nowMS - conversation.endMS
        if quietMS >= defaultGapMS {
            return true
        }
        if isCall && !isCallCurrentlyActive && quietMS >= postMeetingGraceMS {
            return true
        }
        if let matchedWindow, nowMS >= matchedWindow.endMS + postMeetingGraceMS, quietMS >= postMeetingGraceMS {
            return true
        }
        return false
    }

    private static func matchingWindow(for timestampMS: Int64, in windows: [ConversationContextWindow]) -> ConversationContextWindow? {
        windows
            .filter { $0.contains(timestampMS) }
            .min { ($0.endMS - $0.startMS) < ($1.endMS - $1.startMS) }
    }

    private static func matchingWindow(for conversation: Conversation, in windows: [ConversationContextWindow]) -> ConversationContextWindow? {
        windows
            .filter { $0.endMS >= conversation.startMS && $0.startMS <= conversation.endMS }
            .max { lhs, rhs in
                let overlapL = min(lhs.endMS, conversation.endMS) - max(lhs.startMS, conversation.startMS)
                let overlapR = min(rhs.endMS, conversation.endMS) - max(rhs.startMS, conversation.startMS)
                return overlapL < overlapR
            }
    }
}
