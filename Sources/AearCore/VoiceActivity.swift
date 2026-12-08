import Foundation

/// A stretch of audio where somebody talks, counted from the start of its file.
public struct SpeechSpan: Codable, Equatable, Sendable {
    public var startMS: Int64
    public var endMS: Int64

    public var durationMS: Int64 { endMS - startMS }

    public init(startMS: Int64, endMS: Int64) {
        self.startMS = startMS
        self.endMS = endMS
    }
}

/// What the energy of one chunk says about speech in it.
public struct ActivityReport: Equatable, Sendable {
    /// Where the level rises clearly above the local noise floor for long enough to be a voice.
    public var speech: [SpeechSpan]
    /// Quiet stretches between (or around) those, long enough to be a pause.
    public var pauses: [PauseSpan]
    /// Typical noise floor of the chunk in dBFS.
    public var floorDB: Float
    /// Typical level of the loud parts, in dBFS; equal to the floor when nothing stands out.
    public var speechDB: Float

    public var speechMS: Int64 { speech.reduce(0) { $0 + $1.durationMS } }
    /// False when nothing in the chunk rises above its background: no point asking a recogniser.
    public var hasCandidateSpeech: Bool { !speech.isEmpty }

    public init(speech: [SpeechSpan], pauses: [PauseSpan], floorDB: Float, speechDB: Float) {
        self.speech = speech
        self.pauses = pauses
        self.floorDB = floorDB
        self.speechDB = speechDB
    }

    public static let empty = ActivityReport(speech: [], pauses: [], floorDB: -120, speechDB: -120)
}

/// Energy-based voice activity on a per-window level curve (dBFS).
///
/// Unlike a single threshold for the whole chunk, the noise floor is tracked locally (minimum
/// statistics over a few seconds), so a fan that starts halfway, a quiet far speaker next to a
/// loud near one, or a chunk that is 98% silence all still give sensible speech and pauses.
/// Entering and leaving speech use two thresholds (hysteresis), so a level hovering around one
/// line does not chop a word into pieces.
public enum VoiceActivity {
    public struct Settings: Sendable, Equatable {
        public var windowMS: Int
        /// Half width of the window the local noise floor is the minimum of.
        public var floorRadiusMS: Int
        /// Level is smoothed over this many windows before the floor is taken, so a single dip
        /// between two syllables does not pull the floor down.
        public var smoothingWindows: Int
        /// Above the floor by this much, a window can start speech…
        public var enterRiseDB: Float
        /// …and below the floor plus this much, speech ends.
        public var leaveRiseDB: Float
        /// Thresholds also scale with how loud speech is over the floor, so loud close speech
        /// still finds its pauses through room echo.
        public var enterFraction: Float
        public var leaveFraction: Float
        /// Shorter runs of loud windows are clicks, knocks or keys, not a voice.
        public var minimumSpeechMS: Int64
        /// A quiet gap at most this long inside speech does not end it.
        public var bridgeMS: Int64
        /// Silence at least this long counts as a pause.
        public var minimumPauseMS: Int64
        /// A window this far below typical speech is never speech, however far above the floor
        /// it is: with a digitally silent floor, breaths and room echo would otherwise count.
        public var maximumDepthDB: Float
        /// Below this floor, the level is digital silence and is clamped (a muted device would
        /// otherwise make the floor −∞ and every breath look like speech).
        public var absoluteFloorDB: Float

        public init(
            windowMS: Int = 20, floorRadiusMS: Int = 3_000, smoothingWindows: Int = 5,
            enterRiseDB: Float = 9, leaveRiseDB: Float = 5, enterFraction: Float = 0.45, leaveFraction: Float = 0.3,
            minimumSpeechMS: Int64 = 120, bridgeMS: Int64 = 60, minimumPauseMS: Int64 = 250, maximumDepthDB: Float = 35,
            absoluteFloorDB: Float = -96
        ) {
            self.windowMS = windowMS
            self.floorRadiusMS = floorRadiusMS
            self.smoothingWindows = smoothingWindows
            self.enterRiseDB = enterRiseDB
            self.leaveRiseDB = leaveRiseDB
            self.enterFraction = enterFraction
            self.leaveFraction = leaveFraction
            self.minimumSpeechMS = minimumSpeechMS
            self.bridgeMS = bridgeMS
            self.minimumPauseMS = minimumPauseMS
            self.maximumDepthDB = maximumDepthDB
            self.absoluteFloorDB = absoluteFloorDB
        }
    }

    public static let standard = Settings.standard

    /// Speech and pauses in a level curve whose windows are `settings.windowMS` long.
    public static func analyze(levels raw: [Float], settings: Settings = standard) -> ActivityReport {
        let count = raw.count
        guard count >= 10 else { return .empty }
        let windowMS = Int64(max(settings.windowMS, 1))
        let levels = raw.map { max($0, settings.absoluteFloorDB) }

        // Local noise floor: minimum of the smoothed level within ±radius.
        let smoothed = movingAverage(levels, width: max(1, settings.smoothingWindows))
        let radius = max(1, settings.floorRadiusMS / Int(windowMS))
        let floor = movingMinimum(smoothed, radius: radius)

        let sortedFloor = floor.sorted()
        let typicalFloor = sortedFloor[sortedFloor.count / 2]

        // How loud speech is: the upper part of the windows that clearly stand out. Taken only
        // from those, so a chunk that is mostly silence still knows its speech level.
        var risesAboveFloor: [Float] = []
        risesAboveFloor.reserveCapacity(count / 4)
        for index in 0..<count where levels[index] - floor[index] >= settings.enterRiseDB {
            risesAboveFloor.append(levels[index] - floor[index])
        }
        let speechRise: Float
        if risesAboveFloor.isEmpty {
            speechRise = 0
        } else {
            risesAboveFloor.sort()
            speechRise = risesAboveFloor[min(risesAboveFloor.count - 1, Int(Float(risesAboveFloor.count - 1) * 0.9))]
        }
        let leave = max(settings.leaveRiseDB, speechRise * settings.leaveFraction, speechRise - settings.maximumDepthDB)
        let enter = max(settings.enterRiseDB, speechRise * settings.enterFraction, leave + 4)

        // Hysteresis: a speech run starts above `enter` and lasts until the level falls below `leave`.
        var active = [Bool](repeating: false, count: count)
        var inSpeech = false
        for index in 0..<count {
            let rise = levels[index] - floor[index]
            if inSpeech {
                if rise < leave { inSpeech = false }
            } else if rise >= enter {
                inSpeech = true
            }
            active[index] = inSpeech
        }

        // Runs of speech windows, with short gaps bridged and short blips dropped.
        let bridge = Int(settings.bridgeMS / windowMS)
        let minimumSpeech = Int(max(1, settings.minimumSpeechMS / windowMS))
        var runs: [(Int, Int)] = []  // [start, end)
        var index = 0
        while index < count {
            guard active[index] else { index += 1; continue }
            let start = index
            while index < count, active[index] { index += 1 }
            if let last = runs.last, start - last.1 <= bridge {
                runs[runs.count - 1].1 = index
            } else {
                runs.append((start, index))
            }
        }
        runs.removeAll { $0.1 - $0.0 < minimumSpeech }

        let speech = runs.map { SpeechSpan(startMS: Int64($0.0) * windowMS, endMS: Int64($0.1) * windowMS) }
        var pauses: [PauseSpan] = []
        if !speech.isEmpty {
            var cursor: Int64 = 0
            for span in speech {
                if span.startMS - cursor >= settings.minimumPauseMS { pauses.append(PauseSpan(startMS: cursor, endMS: span.startMS)) }
                cursor = span.endMS
            }
            let end = Int64(count) * windowMS
            if end - cursor >= settings.minimumPauseMS { pauses.append(PauseSpan(startMS: cursor, endMS: end)) }
        }
        return ActivityReport(speech: speech, pauses: pauses, floorDB: typicalFloor, speechDB: typicalFloor + speechRise)
    }

    /// How much of `start..<end` is covered by `spans` (sorted, non-overlapping), in ms.
    public static func overlapMS(_ spans: [SpeechSpan], start: Int64, end: Int64) -> Int64 {
        guard end > start, !spans.isEmpty else { return 0 }
        // First span that ends after `start`.
        var low = 0, high = spans.count
        while low < high {
            let mid = (low + high) / 2
            if spans[mid].endMS <= start { low = mid + 1 } else { high = mid }
        }
        var total: Int64 = 0
        var index = low
        while index < spans.count, spans[index].startMS < end {
            total += min(end, spans[index].endMS) - max(start, spans[index].startMS)
            index += 1
        }
        return total
    }

    /// Merges two sorted span lists into one sorted list without overlaps.
    public static func union(_ first: [SpeechSpan], _ second: [SpeechSpan]) -> [SpeechSpan] {
        let all = (first + second).filter { $0.endMS > $0.startMS }.sorted { $0.startMS < $1.startMS }
        var merged: [SpeechSpan] = []
        for span in all {
            if let last = merged.last, span.startMS <= last.endMS {
                merged[merged.count - 1].endMS = max(last.endMS, span.endMS)
            } else {
                merged.append(span)
            }
        }
        return merged
    }

    // MARK: - Internals

    static func movingAverage(_ values: [Float], width: Int) -> [Float] {
        guard width > 1, values.count > 1 else { return values }
        let half = width / 2
        var prefix = [Float](repeating: 0, count: values.count + 1)
        for (index, value) in values.enumerated() { prefix[index + 1] = prefix[index] + value }
        return (0..<values.count).map { index in
            let low = max(0, index - half), high = min(values.count, index + half + 1)
            return (prefix[high] - prefix[low]) / Float(high - low)
        }
    }

    /// Minimum over [i - radius, i + radius] for every i, in O(n) with a monotonic deque.
    static func movingMinimum(_ values: [Float], radius: Int) -> [Float] {
        let count = values.count
        guard count > 0 else { return [] }
        var result = [Float](repeating: 0, count: count)
        var deque = [Int](repeating: 0, count: count)
        var head = 0, tail = 0
        var next = 0  // next index to push
        for index in 0..<count {
            let upper = min(count - 1, index + radius)
            while next <= upper {
                while tail > head, values[deque[tail - 1]] >= values[next] { tail -= 1 }
                deque[tail] = next
                tail += 1
                next += 1
            }
            while deque[head] < index - radius { head += 1 }
            result[index] = values[deque[head]]
        }
        return result
    }
}

/// Decides what to keep of a recogniser's output once the audio's own activity is known.
public enum SpeechGate {
    public struct Settings: Sendable, Equatable {
        /// A segment needs at least this share of its time inside detected speech…
        public var minimumOverlap: Double
        /// …or, when it is short, at least this much speech in absolute terms.
        public var minimumOverlapMS: Int64
        /// Segments with this many spoken characters or fewer are fillers when unsure.
        public var fillerLength: Int
        /// Mean confidence below which a short segment is dropped.
        public var minimumFillerConfidence: Double
        /// Mean confidence below which any segment is dropped.
        public var minimumConfidence: Double
        /// From this mean confidence on, a segment is kept even off detected speech.
        public var trustedConfidence: Double

        public init(
            minimumOverlap: Double = 0.15, minimumOverlapMS: Int64 = 200, fillerLength: Int = 2,
            minimumFillerConfidence: Double = 0.45, minimumConfidence: Double = 0.2, trustedConfidence: Double = 0.8
        ) {
            self.minimumOverlap = minimumOverlap
            self.minimumOverlapMS = minimumOverlapMS
            self.fillerLength = fillerLength
            self.minimumFillerConfidence = minimumFillerConfidence
            self.minimumConfidence = minimumConfidence
            self.trustedConfidence = trustedConfidence
        }
    }

    public static let standard = Settings.standard

    /// One recognised sentence with what is known about it.
    public struct Candidate: Equatable, Sendable {
        public var segment: TranscribedSegment
        /// Mean recogniser confidence over its characters, when the recogniser reported one.
        public var confidence: Double?

        public init(segment: TranscribedSegment, confidence: Double? = nil) {
            self.segment = segment
            self.confidence = confidence
        }
    }

    /// Keeps the segments that sit on actual speech and that the recogniser is sure enough of.
    /// With no speech spans known (`speech == nil`) only confidence decides.
    public static func filter(_ candidates: [Candidate], speech: [SpeechSpan]?, settings: Settings = standard) -> [TranscribedSegment] {
        candidates.compactMap { candidate in
            keep(candidate, speech: speech, settings: settings) ? candidate.segment : nil
        }
    }

    public static func keep(_ candidate: Candidate, speech: [SpeechSpan]?, settings: Settings = standard) -> Bool {
        let segment = candidate.segment
        let spoken = TranscriptText.spokenText(segment.text).count
        guard spoken > 0 else { return false }
        if let confidence = candidate.confidence {
            if confidence < settings.minimumConfidence { return false }
            if spoken <= settings.fillerLength, confidence < settings.minimumFillerConfidence { return false }
        }
        guard let speech else { return true }
        // A recogniser this sure of itself heard a voice, even one too soft for the energy
        // detector (a trailing 「才」 at −80 dBFS); the overlap test is for what it is unsure of.
        if let confidence = candidate.confidence, confidence >= settings.trustedConfidence { return true }
        let length = max(segment.endMS - segment.startMS, 1)
        let overlap = VoiceActivity.overlapMS(speech, start: segment.startMS, end: segment.endMS)
        return Double(overlap) / Double(length) >= settings.minimumOverlap || overlap >= settings.minimumOverlapMS
    }
}

extension VoiceActivity.Settings {
    public static let standard = VoiceActivity.Settings()
}

extension SpeechGate.Settings {
    public static let standard = SpeechGate.Settings()
}
