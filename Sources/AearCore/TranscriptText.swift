import Foundation

/// One sentence of a transcription, timed relative to the start of its audio file.
public struct TranscribedSegment: Codable, Sendable, Equatable, Hashable {
    public var startMS: Int64
    public var endMS: Int64
    public var text: String
    /// Optional speaker attribution from dual-track meeting capture (Left = "我", Right = "对方").
    public var speakerID: String?
    public var speakerLabel: String?
    public var speakerSource: LabelSource?

    public init(
        startMS: Int64,
        endMS: Int64,
        text: String,
        speakerID: String? = nil,
        speakerLabel: String? = nil,
        speakerSource: LabelSource? = nil
    ) {
        self.startMS = startMS
        self.endMS = endMS
        self.text = text
        self.speakerID = speakerID
        self.speakerLabel = speakerLabel
        self.speakerSource = speakerSource
    }
}

/// A run of recognised characters and where it sits in the recording.
public struct TimedPiece: Equatable, Sendable {
    public var text: String
    public var startMS: Int64
    public var endMS: Int64

    public init(text: String, startMS: Int64, endMS: Int64) {
        self.text = text
        self.startMS = startMS
        self.endMS = endMS
    }
}

/// A stretch of audio with no speech in it, counted from the start of its file. Found from the
/// audio's own energy, because the recogniser's character timings run straight through pauses.
public struct PauseSpan: Codable, Equatable, Sendable {
    public var startMS: Int64
    public var endMS: Int64

    public var durationMS: Int64 { endMS - startMS }

    public init(startMS: Int64, endMS: Int64) {
        self.startMS = startMS
        self.endMS = endMS
    }
}

/// Turns raw recogniser output into readable sentences.
public enum TranscriptText {
    /// A sentence is cut after 。！？；… — and after a comma once it is at least this long,
    /// because spoken Chinese often runs on without a full stop.
    public static let commaSplitLength = 30
    /// A pause this long between two characters ends the sentence just as well: recognisers
    /// sometimes leave a gap in their timings where nobody talks.
    public static let pauseSplitMS: Int64 = 800
    /// A sentence is cut here whatever the punctuation says, so that a line stays readable
    /// and starts close to its own audio.
    public static let maxSentenceLength = 50
    /// Silence found in the audio. From this length it can end a sentence, and from the longer
    /// length it always does: a short one may be no more than a comma.
    public static let clausePauseMS: Int64 = 250
    public static let sentencePauseMS: Int64 = 500
    /// A clause pause ends a sentence only once it has this many characters, so that 「第二，」
    /// does not become a line of its own.
    public static let pauseSplitMinLength = 8

    /// Character/word runs → sentences. Each sentence starts at its first spoken piece and
    /// ends where the next sentence starts, so the segments tile the utterance.
    public static func sentences(from pieces: [TimedPiece], endMS: Int64, pauses: [PauseSpan] = []) -> [TranscribedSegment] {
        // Where each pause falls. Recognisers hand the silence to the piece that follows it —
        // 「培训。大家」 comes out as 训[32520–32700] 大[32700–33360] with the pause inside 大 —
        // so a spoken piece that contains the pause's start and runs on past its end comes after
        // the pause, while one that ends inside it, or is only punctuation, comes before it.
        var afterPause: [Int: PauseSpan] = [:]
        for pause in pauses {
            guard let (index, piece) = pieces.enumerated().first(where: { $0.element.endMS > pause.startMS }) else { continue }
            // A spoken piece that ends inside the pause was said before it: the recogniser only
            // stretched its timing into the silence (「我刚才｜我刚才」 with a soft 才).
            let endsInsidePause = piece.endMS <= pause.endMS && piece.startMS < pause.startMS
            let cut = spokenText(piece.text).isEmpty || endsInsidePause ? index + 1 : index
            // Two pauses at one place: the longer one decides.
            if let existing = afterPause[cut], existing.durationMS > pause.durationMS { continue }
            afterPause[cut] = pause
        }

        var drafts: [[TimedPiece]] = []
        var current: [TimedPiece] = []
        var spokenCharacters = 0

        for (index, piece) in pieces.enumerated() {
            if let lastEnd = current.last?.endMS, piece.startMS - lastEnd >= pauseSplitMS, !current.isEmpty {
                drafts.append(current)
                current = []
                spokenCharacters = 0
            }
            if let pause = afterPause[index], !current.isEmpty,
               pause.durationMS >= sentencePauseMS || spokenCharacters >= pauseSplitMinLength {
                drafts.append(current)
                current = []
                spokenCharacters = 0
            }
            current.append(piece)
            spokenCharacters += spokenText(piece.text).count
            let fullStop = endsWithTerminator(piece.text, strong: true)
            let longComma = spokenCharacters >= commaSplitLength && endsWithTerminator(piece.text, strong: false)
            let tooLong = spokenCharacters >= maxSentenceLength
            if fullStop || longComma || tooLong {
                if !current.isEmpty { drafts.append(current) }
                current = []
                spokenCharacters = 0
            }
        }
        if !current.isEmpty { drafts.append(current) }

        var segments: [TranscribedSegment] = []
        for (index, draft) in drafts.enumerated() {
            guard let first = draft.first(where: { !spokenText($0.text).isEmpty }) else { continue }
            let text = normalize(draft.map(\.text).joined())
            guard !text.isEmpty else { continue }
            let nextStart = drafts[(index + 1)...]
                .compactMap { $0.first(where: { !spokenText($0.text).isEmpty })?.startMS }
                .first
            let end: Int64
            if let nextStart, nextStart > first.startMS {
                end = nextStart
            } else {
                // Last sentence of the utterance: wherever the recogniser says speech stops.
                end = max(endMS, draft.last?.endMS ?? 0, first.startMS + 1)
            }
            segments.append(TranscribedSegment(startMS: first.startMS, endMS: end, text: text))
        }
        return segments
    }

    /// Removes the stray spaces recognisers put around CJK characters and full-width punctuation.
    public static func normalize(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var output = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            guard scalar.properties.isWhitespace else {
                output.append(scalar)
                index += 1
                continue
            }
            var lookahead = index
            while lookahead < scalars.count, scalars[lookahead].properties.isWhitespace { lookahead += 1 }
            let previous = output.last
            let next = lookahead < scalars.count ? scalars[lookahead] : nil
            if let previous, let next, isWide(previous) || isWide(next) {
                // 去掉汉字或全角标点旁边的空白
            } else if previous != nil, next != nil {
                output.append(" ")
            }
            index = lookahead
        }
        return String(output).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The characters that carry speech: everything except whitespace and punctuation.
    public static func spokenText(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { !isPunctuation($0) }))
    }

    // MARK: - Internals

    private static func endsWithTerminator(_ text: String, strong: Bool) -> Bool {
        guard let last = text.unicodeScalars.last(where: { !$0.properties.isWhitespace }) else { return false }
        if "。！？!?；;…".unicodeScalars.contains(last) { return true }
        return !strong && "，,、：:".unicodeScalars.contains(last)
    }

    private static func isPunctuation(_ scalar: Unicode.Scalar) -> Bool {
        guard !scalar.properties.isWhitespace else { return true }
        switch scalar.properties.generalCategory {
        case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
             .initialPunctuation, .finalPunctuation, .otherPunctuation, .mathSymbol, .currencySymbol:
            return true
        default:
            return false
        }
    }

    /// CJK characters, kana and full-width punctuation.
    private static func isWide(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x2000...0x206F, 0x3000...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF00...0xFFEF:
            return true
        default:
            return false
        }
    }
}
