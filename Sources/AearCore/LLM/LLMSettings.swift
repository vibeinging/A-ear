import Foundation

/// Built-in OpenAI-compatible model provider presets for Mac A-ear.
public enum LLMPreset: String, Codable, Equatable, Sendable, CaseIterable {
    case deepseek
    case qwen
    case doubao
    case openai
    case ollama
    case custom

    public var label: String {
        switch self {
        case .deepseek: return "DeepSeek"
        case .qwen: return "通义千问 (DashScope)"
        case .doubao: return "火山豆包 (Ark)"
        case .openai: return "OpenAI"
        case .ollama: return "本机 Ollama（纯离线）"
        case .custom: return "自定义 OpenAI 兼容"
        }
    }

    public var defaultBaseURL: String {
        switch self {
        case .deepseek: return "https://api.deepseek.com/v1"
        case .qwen: return "https://dashscope.aliyuncs.com/compatible-mode/v1"
        case .doubao: return "https://ark.cn-beijing.volces.com/api/v3"
        case .openai: return "https://api.openai.com/v1"
        case .ollama: return "http://127.0.0.1:11434/v1"
        case .custom: return "https://api.openai.com/v1"
        }
    }

    public var defaultModel: String {
        switch self {
        case .deepseek: return "deepseek-chat"
        case .qwen: return "qwen-plus"
        case .doubao: return "doubao-1-5-pro-32k-250115"
        case .openai: return "gpt-4o-mini"
        case .ollama: return "qwen2.5:7b"
        case .custom: return "gpt-4o-mini"
        }
    }

    public var requiresAPIKey: Bool {
        self != .ollama
    }
}

/// Configuration for the optional built-in LLM used for overlap fusion, ASR polishing,
/// and in-app conversation summaries. API keys are stored separately in the OS Keychain.
public struct LLMSettings: Equatable, Sendable {
    public var enabled: Bool = false
    public var preset: LLMPreset = .deepseek
    public var baseURL: String = LLMPreset.deepseek.defaultBaseURL
    public var model: String = LLMPreset.deepseek.defaultModel
    public var autoOptimizeOverlaps: Bool = true
    public var autoSummarizeConversations: Bool = true

    public init(
        enabled: Bool = false,
        preset: LLMPreset = .deepseek,
        baseURL: String? = nil,
        model: String? = nil,
        autoOptimizeOverlaps: Bool = true,
        autoSummarizeConversations: Bool = true
    ) {
        self.enabled = enabled
        self.preset = preset
        self.baseURL = baseURL ?? preset.defaultBaseURL
        self.model = model ?? preset.defaultModel
        self.autoOptimizeOverlaps = autoOptimizeOverlaps
        self.autoSummarizeConversations = autoSummarizeConversations
    }

    /// True when this configuration points at a local OpenAI-compatible proxy (e.g. Ollama, LM Studio, local gateway).
    public var isLocalEndpoint: Bool {
        guard let host = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased() else {
            return false
        }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    public var requiresAPIKey: Bool {
        preset.requiresAPIKey && !isLocalEndpoint
    }

    public func isReady(apiKey: String?) -> Bool {
        guard enabled else { return false }
        let trimmedURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty, !trimmedModel.isEmpty else { return false }
        if requiresAPIKey {
            let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return !trimmedKey.isEmpty
        }
        return true
    }

    public mutating func applyPreset(_ newPreset: LLMPreset) {
        preset = newPreset
        baseURL = newPreset.defaultBaseURL
        model = newPreset.defaultModel
    }
}

extension LLMSettings: Codable {
    private enum CodingKeys: String, CodingKey {
        case enabled, preset, baseURL, model, autoOptimizeOverlaps, autoSummarizeConversations
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let decodedPreset = (try? values.decode(LLMPreset.self, forKey: .preset)) ?? .deepseek
        enabled = (try? values.decode(Bool.self, forKey: .enabled)) ?? false
        preset = decodedPreset
        baseURL = (try? values.decode(String.self, forKey: .baseURL)) ?? decodedPreset.defaultBaseURL
        model = (try? values.decode(String.self, forKey: .model)) ?? decodedPreset.defaultModel
        autoOptimizeOverlaps = (try? values.decode(Bool.self, forKey: .autoOptimizeOverlaps)) ?? true
        autoSummarizeConversations = (try? values.decode(Bool.self, forKey: .autoSummarizeConversations)) ?? true
    }
}
