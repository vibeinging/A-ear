import Foundation

/// How speaker diarization / recognition is provided (reserved for future iterations:
/// users can pick a local lightweight model or an online API).
public enum SpeakerDiarizationProvider: String, Codable, Equatable, Sendable {
    /// Disabled: transcripts do not separate speakers.
    case off
    /// On-device lightweight diarization / voiceprint model.
    case localModel
    /// Online speaker diarization / voiceprint API.
    case onlineAPI
}

/// How a speaker profile was created or matched.
public enum SpeakerSource: String, Codable, Equatable, Sendable {
    case manual
    case localModel
    case onlineAPI
}

/// Supported online speaker diarization API presets (direct single-request audio upload).
public enum OnlineDiarizationPreset: String, Codable, Equatable, Sendable, CaseIterable {
    case openAICompatible
    case deepgram

    public var label: String {
        switch self {
        case .openAICompatible: return "OpenAI 兼容接口"
        case .deepgram: return "Deepgram"
        }
    }

    public var defaultBaseURL: String {
        switch self {
        case .openAICompatible: return "https://api.openai.com/v1"
        case .deepgram: return "https://api.deepgram.com/v1"
        }
    }

    public var defaultModel: String {
        switch self {
        case .openAICompatible: return "gpt-4o-transcribe-diarize"
        case .deepgram: return "nova-3"
        }
    }
}

/// Matching strictness for local voiceprint recognition.
public enum SpeakerSensitivity: String, Codable, Equatable, Sendable, CaseIterable {
    case relaxed
    case balanced
    case strict

    public var label: String {
        switch self {
        case .relaxed: return "宽松"
        case .balanced: return "均衡"
        case .strict: return "严格"
        }
    }

    public var matcherSettings: SpeakerMatcher.Settings {
        switch self {
        case .relaxed:
            return SpeakerMatcher.Settings(autoThreshold: 0.62, autoMargin: 0.06, suggestThreshold: 0.45)
        case .balanced:
            return .standard
        case .strict:
            return SpeakerMatcher.Settings(autoThreshold: 0.78, autoMargin: 0.10, suggestThreshold: 0.58)
        }
    }
}

/// User configuration for speaker diarization & voiceprint recognition.
public struct DiarizationSettings: Equatable, Sendable {
    public var provider: SpeakerDiarizationProvider = .localModel
    /// Matching strictness for local CAM++ voiceprints.
    public var sensitivity: SpeakerSensitivity = .balanced
    public var onlinePreset: OnlineDiarizationPreset = .openAICompatible
    public var onlineBaseURL: String = OnlineDiarizationPreset.openAICompatible.defaultBaseURL
    public var onlineModel: String = OnlineDiarizationPreset.openAICompatible.defaultModel
    /// When true in online mode, replace local ASR text with the online provider's transcript.
    public var onlineReplaceText: Bool = false

    public init() {}
}

extension DiarizationSettings: Codable {
    private enum CodingKeys: String, CodingKey {
        case provider, sensitivity, onlinePreset, onlineBaseURL, onlineModel, onlineReplaceText
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        provider = (try? values.decode(SpeakerDiarizationProvider.self, forKey: .provider)) ?? .localModel
        sensitivity = (try? values.decode(SpeakerSensitivity.self, forKey: .sensitivity)) ?? .balanced
        onlinePreset = (try? values.decode(OnlineDiarizationPreset.self, forKey: .onlinePreset)) ?? .openAICompatible
        onlineBaseURL = (try? values.decode(String.self, forKey: .onlineBaseURL)) ?? onlinePreset.defaultBaseURL
        onlineModel = (try? values.decode(String.self, forKey: .onlineModel)) ?? onlinePreset.defaultModel
        onlineReplaceText = (try? values.decode(Bool.self, forKey: .onlineReplaceText)) ?? false
    }
}

/// A known speaker identity (e.g. "我", "张三", or an auto-clustered speaker) with optional voiceprint embedding.
public struct SpeakerRecord: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var isSelf: Bool
    public var source: SpeakerSource
    public var updatedMS: Int64
    /// Optional L2-normalized voiceprint vector (e.g. 256-dim WeSpeaker embedding).
    public var embedding: [Float]?
    /// Number of audio samples blended into `embedding`.
    public var sampleCount: Int
    /// True for automatically created clusters such as "说话人 1" before the user names them.
    public var isAnonymous: Bool

    public var hasVoiceprint: Bool {
        guard let embedding else { return false }
        return !embedding.isEmpty
    }

    public init(
        id: String,
        name: String,
        isSelf: Bool = false,
        source: SpeakerSource = .manual,
        updatedMS: Int64,
        embedding: [Float]? = nil,
        sampleCount: Int = 0,
        isAnonymous: Bool = false
    ) {
        self.id = id
        self.name = name
        self.isSelf = isSelf
        self.source = source
        self.updatedMS = updatedMS
        self.embedding = embedding
        self.sampleCount = sampleCount
        self.isAnonymous = isAnonymous
    }
}

/// Where a sentence's speaker label came from.
public enum LabelSource: String, Codable, Equatable, Sendable {
    /// Set by the user.
    case manual
    /// Matched by voice with high confidence; the user can confirm or change it.
    case auto
    /// Matched by voice with medium confidence; shown as a question, not as a speaker.
    case suggested
}

/// One sentence of a transcript, timed on the wall clock: the start of its chunk plus its
/// offset inside the chunk's audio.
public struct SegmentRecord: Codable, Equatable, Sendable, Identifiable {
    public var id: Int64 = 0
    public var chunkID: Int64
    public var startMS: Int64
    public var endMS: Int64
    public var day: String
    public var text: String
    /// Optional stable speaker identifier (reserved for speaker diarization).
    public var speakerID: String?
    /// Optional human-readable speaker name such as "我" or "说话人 1".
    public var speakerLabel: String?
    /// How the speaker got there. nil for older rows, which were all labelled by hand.
    public var speakerSource: LabelSource?
    /// Voice similarity behind an automatic label or a suggestion, 0…1.
    public var speakerScore: Double?
    /// Sentinel stored in `mergedIntoID` when a dual-track Left-channel utterance is suppressed
    /// non-destructively as office ambient crosstalk (distinct from positive cross-device merge IDs).
    public static let suppressedCrosstalkSentinelID: Int64 = -1

    /// Non-nil when this sentence was folded into another source's canonical sentence at the same time.
    public var mergedIntoID: Int64?
    /// Comma-separated source tiers represented by this canonical sentence (e.g. `"mac,watch"`).
    public var mergedSources: String?
    /// Optional LLM-fused / polished wording; raw `text` remains immutable.
    public var refinedText: String?
    /// Model name that last refined or checked this sentence.
    public var refinedModel: String?

    public init(
        id: Int64 = 0,
        chunkID: Int64,
        startMS: Int64,
        endMS: Int64,
        day: String,
        text: String,
        speakerID: String? = nil,
        speakerLabel: String? = nil,
        speakerSource: LabelSource? = nil,
        speakerScore: Double? = nil,
        mergedIntoID: Int64? = nil,
        mergedSources: String? = nil,
        refinedText: String? = nil,
        refinedModel: String? = nil
    ) {
        self.id = id
        self.chunkID = chunkID
        self.startMS = startMS
        self.endMS = endMS
        self.day = day
        self.text = text
        self.speakerID = speakerID
        self.speakerLabel = speakerLabel
        self.speakerSource = speakerSource
        self.speakerScore = speakerScore
        self.mergedIntoID = mergedIntoID
        self.mergedSources = mergedSources
        self.refinedText = refinedText
        self.refinedModel = refinedModel
    }

    public var mergedSourceTiers: [RecordingSourceTier] {
        RecordingSourceTier.parseCSV(mergedSources)
    }

    public var displayText: String {
        if let refined = refinedText?.trimmingCharacters(in: .whitespacesAndNewlines), !refined.isEmpty {
            return refined
        }
        return text
    }

    public var isAIRefined: Bool {
        !(refinedText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    /// Labelled by the user (or before label sources existed): never overwritten automatically.
    public var isManuallyLabelled: Bool {
        speakerID != nil && (speakerSource == nil || speakerSource == .manual)
    }

    /// The speaker only suggested by voice, waiting for a yes or no.
    public var suggestedSpeaker: String? {
        guard speakerSource == .suggested else { return nil }
        return speakerLabel ?? speakerID
    }

    /// Best display name for the speaker, if known. Suggestions are not a speaker yet.
    public var displaySpeaker: String? {
        if speakerSource == .suggested { return nil }
        if let label = speakerLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            return label
        }
        if let id = speakerID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
            return id
        }
        return nil
    }

    /// Where the sentence starts inside its chunk's audio.
    public func offsetMS(chunkStartMS: Int64) -> Int64 {
        max(0, startMS - chunkStartMS)
    }
}

/// Overview of one day's recordings and transcripts, used by the sidebar calendar list.
public struct DaySummary: Codable, Equatable, Sendable, Identifiable {
    public var id: String { day }
    public var day: String
    public var recordedMS: Int64
    public var chunkCount: Int
    public var sentenceCount: Int

    public init(day: String, recordedMS: Int64, chunkCount: Int, sentenceCount: Int) {
        self.day = day
        self.recordedMS = recordedMS
        self.chunkCount = chunkCount
        self.sentenceCount = sentenceCount
    }
}

public enum TranscriptState: String, Codable, Sendable {
    /// Sentences were found.
    case done
    /// Transcribed in order, but no speech was recognised.
    case empty
    /// The engine gave up; `error` says why.
    case failed
}

/// How the transcription of one chunk ended. A chunk without a row has not been transcribed.
public struct TranscriptRecord: Codable, Equatable, Sendable, Identifiable {
    public var chunkID: Int64
    public var state: TranscriptState
    public var engine: String
    public var error: String
    public var elapsedMS: Int64
    public var finishedMS: Int64

    public var id: Int64 { chunkID }

    public init(chunkID: Int64, state: TranscriptState, engine: String = "", error: String = "",
                elapsedMS: Int64 = 0, finishedMS: Int64) {
        self.chunkID = chunkID
        self.state = state
        self.engine = engine
        self.error = error
        self.elapsedMS = elapsedMS
        self.finishedMS = finishedMS
    }
}
