import XCTest
@testable import AearCore

final class SpeakerMatcherTests: AearTestCase {
    private func unit(_ x: Float, _ y: Float, _ z: Float = 0) -> [Float] {
        let norm = (x * x + y * y + z * z).squareRoot()
        return [x / norm, y / norm, z / norm]
    }

    func testEncodeDecodeRoundTrip() {
        let vector: [Float] = [0.5, -0.25, 0.75, 0.125]
        let data = Voiceprint.encode(vector)
        XCTAssertEqual(Voiceprint.decode(data), vector)
        XCTAssertNil(Voiceprint.decode(Data()))
        XCTAssertNil(Voiceprint.decode(Data([1, 2, 3])))
    }

    func testCosineSimilarity() {
        let a = unit(1, 0)
        let b = unit(0, 1)
        let c = unit(1, 1)
        XCTAssertEqual(Voiceprint.cosine(a, a), 1, accuracy: 1e-5)
        XCTAssertEqual(Voiceprint.cosine(a, b), 0, accuracy: 1e-5)
        XCTAssertEqual(Voiceprint.cosine(a, c), 0.7071, accuracy: 1e-3)
        XCTAssertEqual(Voiceprint.cosine(a, [1]), 0)
    }

    func testDiverseSelectionCoversSpread() {
        // Three nearly identical vectors near (1,0) and one distinct vector at (0,1).
        let vectors = [unit(1, 0.01), unit(1, 0.02), unit(0, 1), unit(1, 0)]
        let picked = Voiceprint.diverse(vectors, limit: 2)
        // Newest (index 3) + farthest (index 2).
        XCTAssertEqual(picked, [2, 3])
    }

    func testMatcherAutoSuggestUnknownAndMargin() {
        let alice = unit(1, 0, 0)
        let bob = unit(0, 1, 0)
        let matcher = SpeakerMatcher(samples: [
            SpeakerSample(speakerID: "alice", segmentID: 1, negative: false, vector: alice),
            SpeakerSample(speakerID: "bob", segmentID: 2, negative: false, vector: bob),
        ])

        // Clearly Alice.
        if case .auto(let id, let score) = matcher.decide(unit(0.95, 0.1, 0)) {
            XCTAssertEqual(id, "alice")
            XCTAssertGreaterThan(score, 0.9)
        } else {
            XCTFail("expected auto match for alice")
        }

        // Right in the middle between Alice and Bob (~0.707 each): margin < 0.08 -> suggested, not auto.
        if case .suggested(_, let score) = matcher.decide(unit(1, 1, 0)) {
            XCTAssertEqual(score, 0.7071, accuracy: 0.01)
        } else {
            XCTFail("expected suggested when runner-up is too close")
        }

        // Orthogonal third speaker -> unknown.
        XCTAssertEqual(matcher.decide(unit(0, 0, 1)), .unknown)
    }

    func testNegativeSampleBlocksMatch() {
        let alice = unit(1, 0, 0)
        // Sounds ~0.75 like Alice (would otherwise auto-match), but user said it is not Alice.
        let impostor = unit(0.75, 0.66, 0)
        let matcher = SpeakerMatcher(samples: [
            SpeakerSample(speakerID: "alice", segmentID: 1, negative: false, vector: alice),
            SpeakerSample(speakerID: "alice", segmentID: 9, negative: true, vector: impostor),
        ])

        // Exact rejected segment is excluded.
        XCTAssertEqual(matcher.decide(alice, segmentID: 9), .unknown)
        // Another segment sounding just like the rejected one is also excluded.
        XCTAssertEqual(matcher.decide(unit(0.72, 0.69, 0), segmentID: 10), .unknown)
        // Real Alice (cosine 0.75 to impostor < 0.85 negativeThreshold) still matches.
        if case .auto(let id, _) = matcher.decide(alice, segmentID: 11) {
            XCTAssertEqual(id, "alice")
        } else {
            XCTFail("expected alice to still match")
        }
    }

    func testPropagationPreservesManualAndBridgesShortSegments() {
        let alice = unit(1, 0, 0)
        let bob = unit(0, 1, 0)
        let matcher = SpeakerMatcher(samples: [
            SpeakerSample(speakerID: "alice", segmentID: 1, negative: false, vector: alice),
            SpeakerSample(speakerID: "bob", segmentID: 2, negative: false, vector: bob),
        ])

        let s1 = SegmentRecord(id: 1, chunkID: 1, startMS: 0, endMS: 2_000, day: "2026-12-04", text: "第一句", speakerID: "alice", speakerLabel: "Alice", speakerSource: .manual)
        // Short segment with no voiceprint, sandwiched between two Alice sentences.
        let s2 = SegmentRecord(id: 2, chunkID: 1, startMS: 2_500, endMS: 3_000, day: "2026-12-04", text: "嗯")
        let s3 = SegmentRecord(id: 3, chunkID: 1, startMS: 3_500, endMS: 5_500, day: "2026-12-04", text: "第三句")
        // Manually labelled as Bob even though its voiceprint looks like Alice: must not be overwritten.
        let s4 = SegmentRecord(id: 4, chunkID: 1, startMS: 6_000, endMS: 8_000, day: "2026-12-04", text: "手动标成Bob", speakerID: "bob", speakerLabel: "Bob", speakerSource: .manual)

        let changes = SpeakerPropagation.plan(
            segments: [s1, s2, s3, s4],
            voiceprints: [1: alice, 3: alice, 4: alice],
            matcher: matcher
        )
        let byID = Dictionary(uniqueKeysWithValues: changes.map { ($0.segmentID, $0) })
        XCTAssertNil(byID[1], "manual label must not change")
        XCTAssertNil(byID[4], "manual label must not be overwritten")
        XCTAssertEqual(byID[3]?.speakerID, "alice")
        XCTAssertEqual(byID[3]?.source, .auto)
        XCTAssertEqual(byID[2]?.speakerID, "alice", "short segment between two Alice sentences should inherit Alice")
        XCTAssertEqual(byID[2]?.source, .auto)
    }

    func testStoreVoiceprintsAndSamplesLifecycle() throws {
        let store = try Store(url: storeURL)

        var chunk = ChunkRecord(startMS: 1_000, durationMS: 10_000, day: "2026-12-04", filePath: "/tmp/a.caf", audioState: .kept)
        try store.insertChunk(&chunk)
        let segs = [
            SegmentRecord(chunkID: chunk.id, startMS: 1_000, endMS: 3_000, day: "2026-12-04", text: "你好", speakerID: "alice", speakerLabel: "Alice", speakerSource: .manual),
            SegmentRecord(chunkID: chunk.id, startMS: 3_500, endMS: 4_000, day: "2026-12-04", text: "嗯"),
        ]
        try store.recordTranscript(TranscriptRecord(chunkID: chunk.id, state: .done, engine: "speech", finishedMS: 10), segments: segs)
        let saved = try store.segments(chunkID: chunk.id)
        XCTAssertEqual(saved.count, 2)

        // Both segments await voiceprints initially.
        XCTAssertEqual(try store.segmentsAwaitingVoiceprint(model: "campplus-v1").count, 2)

        let vec = unit(1, 0, 0)
        try store.saveVoiceprint(segmentID: saved[0].id, vector: vec, speechMS: 1_800, model: "campplus-v1")
        try store.markNoVoiceprint(segmentID: saved[1].id, speechMS: 300, model: "campplus-v1")
        XCTAssertEqual(try store.segmentsAwaitingVoiceprint(model: "campplus-v1").count, 0)
        XCTAssertEqual(try store.voiceprint(segmentID: saved[0].id), vec)
        XCTAssertNil(try store.voiceprint(segmentID: saved[1].id))

        // Manual label without sample is detected and can be adopted.
        let unadopted = try store.manualLabelsWithoutSample()
        XCTAssertEqual(unadopted.map { $0.id }, [saved[0].id])
        try store.addSpeakerSample(speakerID: "alice", segmentID: saved[0].id, negative: false)
        XCTAssertEqual(try store.manualLabelsWithoutSample().count, 0)
        XCTAssertEqual(try store.speakerSamples().count, 1)

        // Deleting speaker clears samples and segment labels.
        try store.upsertSpeaker(SpeakerRecord(id: "alice", name: "Alice", updatedMS: 1))
        try store.deleteSpeaker(id: "alice")
        XCTAssertEqual(try store.speakerSamples().count, 0)
        let afterDelete = try store.segments(chunkID: chunk.id)
        XCTAssertNil(afterDelete[0].speakerID)
        XCTAssertNil(afterDelete[0].speakerSource)
    }

    func testDirectVoiceEnrollmentFeedsSpeakerMatcherAndCounts() throws {
        let store = try Store(url: storeURL)
        try store.upsertSpeaker(SpeakerRecord(id: "spk_self", name: "我", isSelf: true, source: .localModel, updatedMS: 1))
        try store.addSpeakerEnrollment(speakerID: "spk_self", vector: unit(1, 0, 0), speechMS: 3_200, model: "campplus-v1", createdMS: 10)
        try store.addSpeakerEnrollment(speakerID: "spk_self", vector: unit(0.98, 0.1, 0), speechMS: 3_000, model: "campplus-v1", createdMS: 11)

        let counts = try store.speakerSampleCounts(model: "campplus-v1")
        XCTAssertEqual(counts["spk_self"]?.enrolled, 2)
        XCTAssertEqual(counts["spk_self"]?.labelled, 0)

        let samples = try store.speakerSamples()
        XCTAssertEqual(samples.count, 2)
        XCTAssertTrue(samples.allSatisfy { $0.segmentID < 0 && !$0.negative })

        let matcher = SpeakerMatcher(samples: samples)
        if case .auto(let matchedID, _) = matcher.decide(unit(0.99, 0.05, 0)) {
            XCTAssertEqual(matchedID, "spk_self")
        } else {
            XCTFail("Expected enrolled self voiceprint to match automatically")
        }

        try store.deleteSpeakerEnrollments(speakerID: "spk_self")
        XCTAssertEqual(try store.speakerSamples().count, 0)
    }

    func testPropagationPreservesDualTrackRemoteCallerLabel() {
        let me = unit(1, 0, 0)
        let alice = unit(0, 1, 0)
        let matcher = SpeakerMatcher(samples: [
            SpeakerSample(speakerID: "spk_self", segmentID: 1, negative: false, vector: me),
            SpeakerSample(speakerID: "alice", segmentID: 2, negative: false, vector: alice),
        ])

        let s1 = SegmentRecord(id: 1, chunkID: 1, startMS: 0, endMS: 2_000, day: "2026-12-09", text: "喂你好", speakerID: "spk_self", speakerLabel: "我", speakerSource: .auto)
        // Unknown remote caller on dual-track right channel: must keep "对方" even when sounding unknown or near "我".
        let s2 = SegmentRecord(id: 2, chunkID: 1, startMS: 2_200, endMS: 4_000, day: "2026-12-09", text: "喂能听到吗", speakerID: nil, speakerLabel: "对方", speakerSource: .auto)
        // Even if remote track sounds close to "spk_self" (leak/echo), must never overwrite "对方" with "spk_self".
        let s3 = SegmentRecord(id: 3, chunkID: 1, startMS: 4_100, endMS: 5_500, day: "2026-12-09", text: "嗯听到了", speakerID: nil, speakerLabel: "对方", speakerSource: .auto)
        // Remote caller matches known contact Alice: upgrades to Alice.
        let s4 = SegmentRecord(id: 4, chunkID: 1, startMS: 5_600, endMS: 7_500, day: "2026-12-09", text: "那我们开始吧", speakerID: nil, speakerLabel: "对方", speakerSource: .auto)
        let s5 = SegmentRecord(id: 5, chunkID: 1, startMS: 8_000, endMS: 9_500, day: "2026-12-09", text: "好的", speakerID: "spk_self", speakerLabel: "我", speakerSource: .auto)

        let changes = SpeakerPropagation.plan(
            segments: [s1, s2, s3, s4, s5],
            voiceprints: [1: me, 2: unit(0, 0, 1), 3: me, 4: alice, 5: me],
            matcher: matcher
        )
        let byID = Dictionary(uniqueKeysWithValues: changes.map { ($0.segmentID, $0) })
        XCTAssertNil(byID[2], "unknown remote caller must preserve 对方")
        XCTAssertNil(byID[3], "remote caller must never be overwritten as spk_self")
        XCTAssertEqual(byID[4]?.speakerID, "alice")
        XCTAssertEqual(byID[4]?.source, .auto)
    }

    func testPropagationPreservesDualTrackLocalSelfLabelEvenWithoutMatchOrVoiceprint() {
        let me = unit(1, 0, 0)
        let bob = unit(0, 1, 0)
        let matcher = SpeakerMatcher(samples: [
            SpeakerSample(speakerID: "spk_self", segmentID: 1, negative: false, vector: me),
            SpeakerSample(speakerID: "bob", segmentID: 2, negative: false, vector: bob),
        ])

        // Chunk 1: dual-track call with both "我" and "对方"
        let c1ShortSelf = SegmentRecord(id: 10, chunkID: 1, startMS: 0, endMS: 400, day: "2026-12-10", text: "嗯", speakerID: "spk_self", speakerLabel: "我", speakerSource: .auto)
        let c1UnknownVecSelf = SegmentRecord(id: 11, chunkID: 1, startMS: 500, endMS: 3_000, day: "2026-12-10", text: "好的我们继续", speakerID: "spk_self", speakerLabel: "我", speakerSource: .auto)
        let c1Remote = SegmentRecord(id: 12, chunkID: 1, startMS: 3_200, endMS: 5_000, day: "2026-12-10", text: "没问题", speakerID: nil, speakerLabel: "对方", speakerSource: .auto)

        // Chunk 2: dual-track stereo chunk where ONLY "我" spoke (passed via dualTrackChunkIDs, like chunk #1243)
        let c2ShortSelf = SegmentRecord(id: 20, chunkID: 2, startMS: 10_000, endMS: 10_400, day: "2026-12-10", text: "对", speakerID: "spk_self", speakerLabel: "我", speakerSource: .auto)
        let c2UnknownVecSelf = SegmentRecord(id: 21, chunkID: 2, startMS: 10_600, endMS: 13_000, day: "2026-12-10", text: "那今天就先到这里", speakerID: "spk_self", speakerLabel: "我", speakerSource: .auto)
        let c2LooksLikeBobSelf = SegmentRecord(id: 22, chunkID: 2, startMS: 13_500, endMS: 15_500, day: "2026-12-10", text: "拜拜", speakerID: "spk_self", speakerLabel: "我", speakerSource: .auto)

        let changes = SpeakerPropagation.plan(
            segments: [c1ShortSelf, c1UnknownVecSelf, c1Remote, c2ShortSelf, c2UnknownVecSelf, c2LooksLikeBobSelf],
            voiceprints: [
                11: unit(0, 0, 1), // unknown vector
                12: unit(0, 0, 1),
                21: unit(0, 0, 1), // unknown vector
                22: bob,           // even if noisy mic resembles another speaker
            ],
            matcher: matcher,
            dualTrackChunkIDs: [2]
        )
        let byID = Dictionary(uniqueKeysWithValues: changes.map { ($0.segmentID, $0) })
        XCTAssertNil(byID[10], "short dual-track local self segment must not be wiped")
        XCTAssertNil(byID[11], "dual-track local self segment with unknown vector must not be wiped")
        XCTAssertNil(byID[12], "dual-track remote segment must preserve 对方")
        XCTAssertNil(byID[20], "short self-only dual-track chunk segment must not be wiped")
        XCTAssertNil(byID[21], "self-only dual-track chunk segment with unknown vector must not be wiped")
        XCTAssertNil(byID[22], "physical left mic channel must stay spk_self")
    }
}
