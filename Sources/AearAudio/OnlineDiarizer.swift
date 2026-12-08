import AearCore
import Foundation

/// Single-request online speaker diarization client supporting:
/// - OpenAI-compatible `/audio/transcriptions` (`gpt-4o-transcribe-diarize`, `response_format=diarized_json`)
/// - Deepgram `/listen` (`nova-3`, `diarize=true`, `utterances=true`)
public enum OnlineDiarizer {
    public struct Turn: Equatable, Sendable {
        public var startMS: Int64
        public var endMS: Int64
        public var speakerKey: String
        public var text: String
    }

    public enum Failure: Error, LocalizedError {
        case missingAPIKey
        case invalidURL(String)
        case audioDecodeFailed(String)
        case httpError(Int, String)
        case unexpectedResponse(String)

        public var errorDescription: String? {
            switch self {
            case .missingAPIKey:
                return "请先填写在线服务的 API Key"
            case .invalidURL(let raw):
                return "接口地址格式不正确：\(raw)"
            case .audioDecodeFailed(let reason):
                return "无法读取录音文件：\(reason)"
            case .httpError(let code, let body):
                let snippet = body.prefix(200)
                return "在线服务返回 HTTP \(code)：\(snippet)"
            case .unexpectedResponse(let detail):
                return "无法解析在线服务返回的数据：\(detail)"
            }
        }
    }

    public static let keychainAccount = "online-diarization-api-key"

    /// Verifies that the configured Base URL and API Key are accepted by the remote service.
    public static func testConnection(settings: DiarizationSettings, apiKey: String) async throws -> String {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw Failure.missingAPIKey }
        let base = normalizedBaseURL(settings.onlineBaseURL, fallback: settings.onlinePreset.defaultBaseURL)

        var request: URLRequest
        switch settings.onlinePreset {
        case .openAICompatible:
            guard let url = URL(string: "\(base)/models") else { throw Failure.invalidURL(base) }
            request = URLRequest(url: url, timeoutInterval: 15)
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        case .deepgram:
            guard let url = URL(string: "\(base)/projects") else { throw Failure.invalidURL(base) }
            request = URLRequest(url: url, timeoutInterval: 15)
            request.setValue("Token \(key)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw Failure.unexpectedResponse("无 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            throw Failure.httpError(http.statusCode, String(decoding: data, as: UTF8.self))
        }
        return "连接成功（\(settings.onlinePreset.label) · HTTP \(http.statusCode)）"
    }

    /// Sends one audio chunk to the configured online API and applies speaker labels (or full
    /// diarized segments when `settings.onlineReplaceText == true`) into `store`.
    @discardableResult
    public static func processChunk(
        _ chunk: ChunkRecord,
        store: Store,
        settings: DiarizationSettings,
        apiKey: String
    ) async throws -> Int {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw Failure.missingAPIKey }
        guard chunk.audioState == .kept, FileManager.default.fileExists(atPath: chunk.filePath) else { return 0 }

        let wavData = try encodeWAV16kMono(from: chunk.fileURL)
        let turns: [Turn]
        switch settings.onlinePreset {
        case .openAICompatible:
            turns = try await callOpenAICompatible(wavData: wavData, settings: settings, apiKey: key)
        case .deepgram:
            turns = try await callDeepgram(wavData: wavData, settings: settings, apiKey: key)
        }
        guard !turns.isEmpty else { return 0 }

        // Map provider speaker keys ("0", "SPEAKER_00", etc.) to persistent speaker records.
        let existingSpeakers = (try? store.speakers()) ?? []
        var speakerMap: [String: SpeakerRecord] = [:]
        var nextNumber = nextSpeakerIndex(in: existingSpeakers)
        let nowMS = DayTime.nowMS()

        for turn in turns {
            guard speakerMap[turn.speakerKey] == nil else { continue }
            if let named = existingSpeakers.first(where: { $0.name.caseInsensitiveCompare(turn.speakerKey) == .orderedSame }) {
                speakerMap[turn.speakerKey] = named
            } else {
                let id = "spk_online_\(sanitizeKey(turn.speakerKey))"
                if let existing = existingSpeakers.first(where: { $0.id == id }) {
                    speakerMap[turn.speakerKey] = existing
                } else {
                    let created = SpeakerRecord(
                        id: id,
                        name: "说话人 \(nextNumber)",
                        isSelf: false,
                        source: .onlineAPI,
                        updatedMS: nowMS,
                        isAnonymous: true
                    )
                    nextNumber += 1
                    try? store.upsertSpeaker(created)
                    speakerMap[turn.speakerKey] = created
                }
            }
        }

        let currentSegments = try store.segments(chunkID: chunk.id)
        if settings.onlineReplaceText || currentSegments.isEmpty {
            let newSegments = turns.compactMap { turn -> SegmentRecord? in
                let text = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                let spk = speakerMap[turn.speakerKey]
                return SegmentRecord(
                    chunkID: chunk.id,
                    startMS: chunk.startMS + turn.startMS,
                    endMS: chunk.startMS + max(turn.endMS, turn.startMS + 100),
                    day: chunk.day,
                    text: text,
                    speakerID: spk?.id,
                    speakerLabel: spk?.name,
                    speakerSource: .auto,
                    speakerScore: nil
                )
            }
            guard !newSegments.isEmpty else { return 0 }
            let record = TranscriptRecord(
                chunkID: chunk.id,
                state: .done,
                engine: "online:\(settings.onlinePreset.rawValue)",
                elapsedMS: 0,
                finishedMS: nowMS
            )
            try store.recordTranscript(record, segments: newSegments)
            return newSegments.count
        }

        // Align online speaker turns onto existing local segments without touching manual labels.
        var updatedCount = 0
        try store.transaction {
            for segment in currentSegments where !segment.isManuallyLabelled {
                let relStart = max(0, segment.startMS - chunk.startMS)
                let relEnd = max(relStart + 1, segment.endMS - chunk.startMS)
                guard let best = bestOverlappingTurn(relStart: relStart, relEnd: relEnd, turns: turns),
                      let spk = speakerMap[best.speakerKey] else { continue }
                try store.updateSegmentSpeaker(
                    segmentID: segment.id,
                    speakerID: spk.id,
                    speakerLabel: spk.name,
                    source: .auto,
                    score: nil
                )
                updatedCount += 1
            }
        }
        return updatedCount
    }

    // MARK: - Provider HTTP Calls

    private static func callOpenAICompatible(wavData: Data, settings: DiarizationSettings, apiKey: String) async throws -> [Turn] {
        let base = normalizedBaseURL(settings.onlineBaseURL, fallback: OnlineDiarizationPreset.openAICompatible.defaultBaseURL)
        guard let url = URL(string: "\(base)/audio/transcriptions") else {
            throw Failure.invalidURL(base)
        }
        let boundary = "AearBoundary-\(UUID().uuidString)"
        var body = Data()

        func appendField(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }

        let model = settings.onlineModel.trimmingCharacters(in: .whitespacesAndNewlines)
        appendField("model", model.isEmpty ? OnlineDiarizationPreset.openAICompatible.defaultModel : model)
        appendField("response_format", "diarized_json")
        appendField("language", "zh")

        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"chunk.wav\"\r\n".utf8))
        body.append(Data("Content-Type: audio/wav\r\n\r\n".utf8))
        body.append(wavData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: url, timeoutInterval: 180)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw Failure.unexpectedResponse("无 HTTP 响应") }
        guard (200...299).contains(http.statusCode) else {
            throw Failure.httpError(http.statusCode, String(decoding: data, as: UTF8.self))
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let segments = json["segments"] as? [[String: Any]] else {
            throw Failure.unexpectedResponse("返回中缺少 segments 字段")
        }
        return segments.compactMap { item in
            guard let start = item["start"] as? Double,
                  let end = item["end"] as? Double else { return nil }
            let speaker = (item["speaker"] as? String) ?? "0"
            let text = (item["text"] as? String) ?? ""
            return Turn(startMS: Int64(start * 1000), endMS: Int64(end * 1000), speakerKey: speaker, text: text)
        }
    }

    private static func callDeepgram(wavData: Data, settings: DiarizationSettings, apiKey: String) async throws -> [Turn] {
        let base = normalizedBaseURL(settings.onlineBaseURL, fallback: OnlineDiarizationPreset.deepgram.defaultBaseURL)
        let model = settings.onlineModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosenModel = model.isEmpty ? OnlineDiarizationPreset.deepgram.defaultModel : model
        guard var components = URLComponents(string: "\(base)/listen") else {
            throw Failure.invalidURL(base)
        }
        components.queryItems = [
            URLQueryItem(name: "model", value: chosenModel),
            URLQueryItem(name: "language", value: "zh-CN"),
            URLQueryItem(name: "diarize", value: "true"),
            URLQueryItem(name: "utterances", value: "true"),
            URLQueryItem(name: "smart_format", value: "true"),
        ]
        guard let url = components.url else { throw Failure.invalidURL(base) }

        var request = URLRequest(url: url, timeoutInterval: 180)
        request.httpMethod = "POST"
        request.setValue("Token \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
        request.httpBody = wavData

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw Failure.unexpectedResponse("无 HTTP 响应") }
        guard (200...299).contains(http.statusCode) else {
            throw Failure.httpError(http.statusCode, String(decoding: data, as: UTF8.self))
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [String: Any],
              let utterances = results["utterances"] as? [[String: Any]] else {
            throw Failure.unexpectedResponse("返回中缺少 results.utterances 字段")
        }
        return utterances.compactMap { item in
            guard let start = item["start"] as? Double,
                  let end = item["end"] as? Double else { return nil }
            let speaker: String
            if let num = item["speaker"] as? Int {
                speaker = String(num)
            } else if let str = item["speaker"] as? String {
                speaker = str
            } else {
                speaker = "0"
            }
            let text = (item["transcript"] as? String) ?? ""
            return Turn(startMS: Int64(start * 1000), endMS: Int64(end * 1000), speakerKey: speaker, text: text)
        }
    }

    // MARK: - Helpers

    private static func normalizedBaseURL(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? fallback : trimmed
        return base.hasSuffix("/") ? String(base.dropLast()) : base
    }

    private static func bestOverlappingTurn(relStart: Int64, relEnd: Int64, turns: [Turn]) -> Turn? {
        var bestOverlap: Int64 = 0
        var winner: Turn?
        var nearestDist = Int64.max
        var nearest: Turn?
        for turn in turns {
            let overlap = min(relEnd, turn.endMS) - max(relStart, turn.startMS)
            if overlap > bestOverlap {
                bestOverlap = overlap
                winner = turn
            }
            let dist = relEnd < turn.startMS ? (turn.startMS - relEnd) : (relStart > turn.endMS ? (relStart - turn.endMS) : 0)
            if dist < nearestDist {
                nearestDist = dist
                nearest = turn
            }
        }
        if let winner, bestOverlap > 0 { return winner }
        return nearestDist <= 1_500 ? nearest : nil
    }

    private static func nextSpeakerIndex(in speakers: [SpeakerRecord]) -> Int {
        var highest = 0
        for spk in speakers where spk.name.hasPrefix("说话人 ") {
            if let num = Int(spk.name.dropFirst("说话人 ".count).trimmingCharacters(in: .whitespaces)) {
                highest = max(highest, num)
            }
        }
        return highest + 1
    }

    private static func sanitizeKey(_ raw: String) -> String {
        let allowed = raw.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "_" }
        return allowed.isEmpty ? "0" : allowed
    }

    /// Encodes a chunk audio file into a 16 kHz mono 16-bit PCM WAV payload in memory.
    static func encodeWAV16kMono(from url: URL) throws -> Data {
        let samples: [Float]
        do {
            samples = try VoiceprintService.readMono16k(url)
        } catch {
            throw Failure.audioDecodeFailed(error.localizedDescription)
        }
        let sampleRate: UInt32 = 16_000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let dataByteCount = UInt32(samples.count * 2)
        let riffSize = UInt32(36) + dataByteCount
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)

        var data = Data(capacity: 44 + Int(dataByteCount))
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(Data("RIFF".utf8))
        appendLE(riffSize)
        data.append(Data("WAVE".utf8))
        data.append(Data("fmt ".utf8))
        appendLE(UInt32(16))
        appendLE(UInt16(1)) // PCM
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(Data("data".utf8))
        appendLE(dataByteCount)

        for s in samples {
            let clamped = max(-1.0, min(1.0, s))
            let int16 = Int16(clamped * 32767.0)
            appendLE(int16)
        }
        return data
    }
}
