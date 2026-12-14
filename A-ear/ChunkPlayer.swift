import AVFoundation
import AearCore
import Combine
import Foundation
@preconcurrency import AVFAudio

enum PlayerError: LocalizedError {
    case noOutput

    var errorDescription: String? {
        switch self {
        case .noOutput: return "这台 Mac 现在没有能出声的设备"
        }
    }
}

/// Plays a chunk from the sentence that was asked for, on to the end of the chunk, with
/// seeking, ±10s skip, variable playback speed, and live sentence tracking.
@MainActor
final class ChunkPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let supportedRates: [Float] = [1.0, 1.25, 1.5, 2.0]

    /// The sentence that was asked for; nil when nothing is loaded.
    @Published private(set) var segment: SegmentRecord?
    /// The sentence being heard. It moves on as playback does.
    @Published private(set) var nowPlaying: SegmentRecord?
    @Published private(set) var isPlaying = false
    /// The wall-clock instant being heard.
    @Published private(set) var heardMS: Int64 = 0
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var playbackRate: Float = 1.0

    var progress: Double {
        guard duration > 0 else { return 0 }
        return min(max(currentTime / duration, 0), 1)
    }

    var rateLabel: String {
        playbackRate == floor(playbackRate)
            ? "\(Int(playbackRate))x"
            : String(format: "%gx", playbackRate)
    }

    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var chunkID: Int64 = 0
    private var chunkStartMS: Int64 = 0
    private var sentences: [SegmentRecord] = []
    /// Wall-clock instant at which playback pauses by itself; set when one sentence is played alone.
    private var pauseAtMS: Int64?
    /// True while one sentence is being played on its own.
    @Published private(set) var isSingleSentence = false
    /// Invoked when continuous playback naturally reaches the end of a chunk, so the caller can
    /// seamlessly advance into the next chunk of the same conversation.
    var onChunkFinished: ((_ finishedChunkID: Int64, _ lastSegmentID: Int64?) -> Void)?

    /// Sentences start at their first recognised character; a little lead-in keeps the first
    /// syllable whole, a little tail keeps the last one.
    static let leadInMS: Int64 = 200
    static let tailMS: Int64 = 300

    /// Plays `chunk` from where `segment` starts. With `onlyThis`, pauses at the end of the
    /// sentence; play resumes from there and carries on through the chunk.
    func play(chunk: ChunkRecord, sentences: [SegmentRecord], from segment: SegmentRecord, onlyThis: Bool = false) throws {
        let player = try AVAudioPlayer(contentsOf: chunk.fileURL)
        player.delegate = self
        player.enableRate = true
        player.rate = playbackRate
        player.prepareToPlay()
        let lead = onlyThis ? Self.leadInMS : 0
        let targetTime = min(
            max(0, Double(segment.offsetMS(chunkStartMS: chunk.startMS) - lead) / 1000),
            max(0, player.duration - 0.05)
        )
        player.currentTime = targetTime
        guard player.play() else { throw PlayerError.noOutput }
        self.player = player
        chunkID = chunk.id
        chunkStartMS = chunk.startMS
        self.sentences = sentences
        self.segment = segment
        nowPlaying = segment
        pauseAtMS = onlyThis ? segment.endMS + Self.tailMS : nil
        isSingleSentence = onlyThis
        duration = player.duration
        currentTime = targetTime
        isPlaying = true
        tick()
        startTimer()
    }

    func togglePause() {
        guard let player else { return }
        if player.isPlaying {
            player.pause()
            stopTimer()
        } else {
            // Resuming after a single sentence carries on through the chunk.
            pauseAtMS = nil
            isSingleSentence = false
            player.rate = playbackRate
            player.play()
            startTimer()
        }
        isPlaying = player.isPlaying
    }

    func skip(seconds delta: Double) {
        guard let player, player.duration > 0 else { return }
        let next = min(max(0, player.currentTime + delta), max(0, player.duration - 0.05))
        pauseAtMS = nil
        isSingleSentence = false
        player.currentTime = next
        tick()
    }

    func seek(toFraction fraction: Double) {
        guard let player, player.duration > 0 else { return }
        let clamped = min(max(fraction, 0), 1)
        pauseAtMS = nil
        isSingleSentence = false
        player.currentTime = clamped * max(0, player.duration - 0.05)
        tick()
    }

    func cycleRate() {
        let index = Self.supportedRates.firstIndex(of: playbackRate) ?? 0
        let next = Self.supportedRates[(index + 1) % Self.supportedRates.count]
        setRate(next)
    }

    func setRate(_ rate: Float) {
        playbackRate = rate
        player?.rate = rate
    }

    func stop() {
        player?.stop()
        player = nil
        chunkID = 0
        pauseAtMS = nil
        isSingleSentence = false
        segment = nil
        nowPlaying = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        stopTimer()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            let finishedChunk = self.chunkID
            let lastSegID = self.nowPlaying?.id ?? self.sentences.last?.id
            let wasSingle = self.isSingleSentence
            self.stop()
            if flag && !wasSingle, finishedChunk > 0 {
                self.onChunkFinished?(finishedChunk, lastSegID)
            }
        }
    }

    private func tick() {
        guard let player else { return }
        let nextTime = player.currentTime
        if currentTime != nextTime { currentTime = nextTime }
        let nextDuration = player.duration
        if duration != nextDuration { duration = nextDuration }
        let nextHeard = chunkStartMS + Int64(nextTime * 1000)
        if heardMS != nextHeard { heardMS = nextHeard }
        if let pauseAtMS, nextHeard >= pauseAtMS, player.isPlaying {
            player.pause()
            if isPlaying { isPlaying = false }
            self.pauseAtMS = nil
            stopTimer()
        }
        guard let index = sentences.lastIndex(where: { $0.startMS <= nextHeard }) else { return }
        if nowPlaying?.id != sentences[index].id { nowPlaying = sentences[index] }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        // 50 ms is fine enough to stop right after a sentence instead of into the next one.
        timer?.tolerance = 0.01
    }
}
