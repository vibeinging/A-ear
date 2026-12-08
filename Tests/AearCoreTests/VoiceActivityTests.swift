import XCTest
@testable import AearCore

final class VoiceActivityTests: XCTestCase {
    /// Builds a 20 ms level curve from (dBFS, milliseconds) pieces.
    private func curve(_ parts: [(Float, Int)]) -> [Float] {
        parts.flatMap { level, ms in [Float](repeating: level, count: ms / 20) }
    }

    func testPureBackgroundHasNoSpeech() {
        let report = VoiceActivity.analyze(levels: curve([(-60, 300_000)]))
        XCTAssertFalse(report.hasCandidateSpeech)
        XCTAssertTrue(report.pauses.isEmpty)
    }

    func testDigitalSilenceHasNoSpeech() {
        let report = VoiceActivity.analyze(levels: curve([(-200, 10_000)]))
        XCTAssertFalse(report.hasCandidateSpeech)
    }

    func testFindsPausesBetweenSentences() {
        let levels = curve([(-60, 1_000), (-20, 2_000), (-60, 400), (-22, 1_500), (-60, 600), (-25, 1_000), (-60, 1_000)])
        let report = VoiceActivity.analyze(levels: levels)
        XCTAssertEqual(report.speech.count, 3)
        XCTAssertEqual(report.speech.first?.startMS, 1_000)
        // Leading pause, two inner pauses, trailing pause.
        XCTAssertEqual(report.pauses.map(\.startMS), [0, 3_000, 4_900, 6_500])
        XCTAssertEqual(report.pauses.map(\.endMS), [1_000, 3_400, 5_500, 7_500])
    }

    /// The old scanner took the 95th percentile of the whole chunk as speech level: with only
    /// a few seconds of speech in five minutes it saw no speech and no pauses at all.
    func testSparseSpeechInLongChunkStillFindsPauses() {
        var parts: [(Float, Int)] = [(-70, 120_000)]
        parts += [(-40, 2_000), (-70, 500), (-42, 2_500)]
        parts += [(-70, 175_000)]
        let report = VoiceActivity.analyze(levels: curve(parts))
        XCTAssertEqual(report.speech.count, 2)
        XCTAssertTrue(report.pauses.contains(PauseSpan(startMS: 122_000, endMS: 122_500)))
    }

    /// A quiet far speaker (30 dB below a loud near one) is still speech, not a pause.
    func testQuietSpeakerIsNotAPause() {
        let levels = curve([(-75, 1_000), (-15, 3_000), (-75, 500), (-45, 3_000), (-75, 1_000)])
        let report = VoiceActivity.analyze(levels: levels)
        XCTAssertEqual(report.speech.count, 2)
        XCTAssertEqual(report.speech.last?.startMS, 4_500)
    }

    /// Background that steps up halfway (a fan switching on) becomes the new floor.
    func testFloorFollowsChangingBackground() {
        let levels = curve([(-80, 10_000), (-50, 30_000)])
        let report = VoiceActivity.analyze(levels: levels)
        XCTAssertLessThanOrEqual(report.speechMS, 3_200, "only the step itself may look like speech")
    }

    func testClicksAreNotSpeech() {
        var parts: [(Float, Int)] = []
        for _ in 0..<50 { parts += [(-90, 940), (-30, 60)] }
        XCTAssertFalse(VoiceActivity.analyze(levels: curve(parts)).hasCandidateSpeech)
    }

    /// Echo after a sentence sits far above a digitally silent floor; the pause still counts.
    func testEchoAboveSilentFloorStillPauses() {
        let levels = curve([(-93, 500), (-15, 2_000), (-52, 100), (-80, 220), (-15, 2_000), (-93, 500)])
        let report = VoiceActivity.analyze(levels: levels)
        XCTAssertEqual(report.speech.count, 2)
        XCTAssertTrue(report.pauses.contains { $0.startMS == 2_500 && $0.durationMS >= 300 })
    }

    func testMovingMinimum() {
        XCTAssertEqual(VoiceActivity.movingMinimum([5, 3, 4, 1, 6, 7, 8], radius: 1), [3, 3, 1, 1, 1, 6, 7])
        XCTAssertEqual(VoiceActivity.movingMinimum([2], radius: 3), [2])
    }

    func testOverlapAndUnion() {
        let spans = [SpeechSpan(startMS: 0, endMS: 100), SpeechSpan(startMS: 200, endMS: 300)]
        XCTAssertEqual(VoiceActivity.overlapMS(spans, start: 50, end: 250), 100)
        XCTAssertEqual(VoiceActivity.overlapMS(spans, start: 100, end: 200), 0)
        XCTAssertEqual(
            VoiceActivity.union(spans, [SpeechSpan(startMS: 90, endMS: 210)]),
            [SpeechSpan(startMS: 0, endMS: 300)]
        )
    }
}

final class SpeechGateTests: XCTestCase {
    private let speech = [SpeechSpan(startMS: 1_000, endMS: 4_000)]

    private func candidate(_ text: String, _ start: Int64, _ end: Int64, _ confidence: Double? = nil) -> SpeechGate.Candidate {
        SpeechGate.Candidate(segment: TranscribedSegment(startMS: start, endMS: end, text: text), confidence: confidence)
    }

    func testKeepsSentenceOnSpeech() {
        XCTAssertTrue(SpeechGate.keep(candidate("今天开会说三件事", 1_200, 3_000, 0.8), speech: speech))
    }

    func testDropsTextWhereNobodySpoke() {
        XCTAssertFalse(SpeechGate.keep(candidate("今天开会说三件事", 10_000, 12_000, 0.6), speech: speech))
        XCTAssertFalse(SpeechGate.keep(candidate("今天开会说三件事", 10_000, 12_000), speech: speech))
    }

    /// A soft last word the energy missed, recognised with high confidence, stays.
    func testKeepsConfidentSegmentOffDetectedSpeech() {
        XCTAssertTrue(SpeechGate.keep(candidate("才。", 10_000, 12_000, 0.94), speech: speech))
    }

    /// The tail of a sentence runs on to the next one; a little real speech is enough.
    func testKeepsLongSegmentWithSomeSpeech() {
        XCTAssertTrue(SpeechGate.keep(candidate("好的", 3_700, 9_000, 0.9), speech: speech))
    }

    func testDropsUnsureFiller() {
        XCTAssertFalse(SpeechGate.keep(candidate("嗯", 1_200, 1_500, 0.41), speech: speech))
        XCTAssertTrue(SpeechGate.keep(candidate("嗯", 1_200, 1_500, 0.9), speech: speech))
    }

    func testDropsVeryUnsureSentence() {
        XCTAssertFalse(SpeechGate.keep(candidate("这是一句很长的话", 1_200, 3_000, 0.1), speech: speech))
    }

    func testWithoutSpeechSpansOnlyConfidenceDecides() {
        XCTAssertTrue(SpeechGate.keep(candidate("今天开会", 10_000, 12_000, 0.6), speech: nil))
        XCTAssertFalse(SpeechGate.keep(candidate("嗯", 10_000, 12_000, 0.3), speech: nil))
    }

    func testPunctuationOnlyIsDropped() {
        XCTAssertFalse(SpeechGate.keep(candidate("。", 1_200, 1_500), speech: speech))
    }
}

final class ChunkCutPolicyTests: XCTestCase {
    private let rate = 16_000.0
    private let window: Int64 = 320  // 20 ms

    private func policy() -> ChunkCutPolicy {
        ChunkCutPolicy(targetFrames: 16_000 * 10, graceFrames: 16_000 * 2, quietFrames: 4_000, sampleRate: rate)
    }

    private func feed(_ policy: inout ChunkCutPolicy, _ level: Float, ms: Int, written: inout Int64) -> Int64? {
        for _ in 0..<(ms / 20) {
            policy.observe(levelDB: level, frames: window)
            written += window
            if policy.shouldCut(framesWritten: written) { return written }
        }
        return nil
    }

    func testNeverCutsBeforeTarget() {
        var cut = policy()
        var written: Int64 = 0
        XCTAssertNil(feed(&cut, -80, ms: 9_900, written: &written))
    }

    func testCutsInFirstPauseAfterTarget() {
        var cut = policy()
        var written: Int64 = 0
        _ = feed(&cut, -80, ms: 500, written: &written)
        for _ in 0..<5 {
            _ = feed(&cut, -20, ms: 1_800, written: &written)
            _ = feed(&cut, -80, ms: 100, written: &written)  // gaps between words: too short
        }
        XCTAssertEqual(written, 16_000 * 10, "the last word gap is too short to cut in")
        XCTAssertNil(feed(&cut, -20, ms: 1_000, written: &written))
        let at = feed(&cut, -80, ms: 600, written: &written)
        // 250 ms (rounded up to whole 20 ms windows) into the pause that started at 11 s.
        XCTAssertEqual(at, 16_000 * 11 + 13 * 320)
    }

    func testCutsAfterGraceWhenNobodyPauses() {
        var cut = policy()
        var written: Int64 = 0
        _ = feed(&cut, -80, ms: 500, written: &written)
        let at = feed(&cut, -20, ms: 20_000, written: &written)
        XCTAssertEqual(at, 16_000 * 12)
    }

    /// Echo far above a digitally silent floor is still quiet compared with the speech before it.
    func testEchoAfterLoudSpeechCountsAsQuiet() {
        var cut = policy()
        var written: Int64 = 0
        _ = feed(&cut, -110, ms: 200, written: &written)
        _ = feed(&cut, -15, ms: 10_000, written: &written)
        XCTAssertNotNil(feed(&cut, -55, ms: 400, written: &written))
    }

    func testSteadyNoiseBecomesFloor() {
        var cut = policy()
        var written: Int64 = 0
        _ = feed(&cut, -90, ms: 200, written: &written)
        // A fan comes on: after a while its level is the floor, and so it is quiet.
        for _ in 0..<(25_000 / 20) { cut.observe(levelDB: -50, frames: window) }
        XCTAssertEqual(cut.floorDB ?? -120, -50, accuracy: 0.5)
        var quiet = cut
        quiet.observe(levelDB: -50, frames: 320)
        XCTAssertGreaterThan(quiet.quietRun, 0)
    }
}
