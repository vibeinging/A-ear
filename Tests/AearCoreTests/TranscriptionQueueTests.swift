import XCTest
@testable import AearCore

/// Answers from a script, by file name, and remembers what it was asked.
final class FakeTranscriber: ChunkTranscribing, @unchecked Sendable {
    struct Refused: Error, LocalizedError {
        var errorDescription: String? { "语言包没装" }
    }

    /// While closed, calls wait; a test uses it to add a chunk in the middle of a run.
    let gate = Gate()
    private let lock = NSLock()
    private let scripted: [String: Result<TranscriptOutcome, Error>]
    private var asked: [String] = []

    init(_ scripted: [String: Result<TranscriptOutcome, Error>]) {
        self.scripted = scripted
    }

    func transcribeChunk(at fileURL: URL) async throws -> TranscriptOutcome {
        let answer: Result<TranscriptOutcome, Error> = lock.withLock {
            asked.append(fileURL.lastPathComponent)
            return scripted[fileURL.lastPathComponent] ?? .success(TranscriptOutcome(engine: "test"))
        }
        await gate.pass()
        return try answer.get()
    }

    var calls: [String] {
        lock.withLock { asked }
    }
}

actor Gate {
    private var closed = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func close() { closed = true }

    func open() {
        closed = false
        waiters.forEach { $0.resume() }
        waiters = []
    }

    func pass() async {
        guard closed else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

final class TranscriptionQueueTests: AearTestCase {
    private var store: Store!
    private var transcriber: FakeTranscriber!
    private var events: EventBox<TranscriptionEvent>!
    private var root: URL { scratch.appendingPathComponent("Recordings", isDirectory: true) }
    /// `chunkRecord` makes every chunk five minutes long.
    private let chunkDuration: Int64 = 300_000

    override func setUpWithError() throws {
        try super.setUpWithError()
        store = try Store(url: storeURL)
        events = EventBox()
    }

    private func insert(_ stem: String, day: String = "2026-12-04") throws -> ChunkRecord {
        let url = try writeFile(StorageLayout.dayDirectory(root: root, day: day).appendingPathComponent("\(stem).caf"), bytes: 100)
        var record = chunkRecord(url)
        try store.insertChunk(&record)
        return record
    }

    private func makeQueue(_ scripted: [String: Result<TranscriptOutcome, Error>]) async -> TranscriptionQueue {
        transcriber = FakeTranscriber(scripted)
        let queue = TranscriptionQueue(store: store, transcriber: transcriber!, clock: FixedClock(noon(on: "2026-12-04")))
        let events = events!
        await queue.setEventHandler { events.push($0) }
        return queue
    }

    private func spoken(_ text: String, from startMS: Int64, to endMS: Int64) -> TranscribedSegment {
        TranscribedSegment(startMS: startMS, endMS: endMS, text: text)
    }

    func testTranscribesWhatIsWaitingOldestFirstAndPutsItOnTheClock() async throws {
        let later = try insert("150000")
        let earlier = try insert("143000")
        let yesterday = try insert("160000", day: "2026-12-03")
        let queue = await makeQueue([
            "150000.caf": .success(TranscriptOutcome(engine: "speechTranscriber", segments: [spoken("下午的话", from: 2_000, to: 5_000)], elapsedMS: 700)),
            "143000.caf": .success(TranscriptOutcome(engine: "speechTranscriber", segments: [spoken("开头一句", from: 1_000, to: 3_000), spoken("后面一句", from: 4_000, to: 4_500)], elapsedMS: 600)),
            "160000.caf": .success(TranscriptOutcome(engine: "speechTranscriber", segments: [
                spoken("偏得太远的被拉回到块内", from: -500, to: 400_000), spoken("  ", from: 1, to: 2),
            ], elapsedMS: 500)),
        ])

        await queue.run()

        XCTAssertEqual(transcriber.calls, ["160000.caf", "143000.caf", "150000.caf"])
        XCTAssertEqual(try store.segments(onDay: "2026-12-04").map(\.text), ["开头一句", "后面一句", "下午的话"])
        // The engine counts from the chunk's audio; the sentence is placed at the chunk's start.
        let afternoon = try store.segments(onDay: "2026-12-04").last!
        XCTAssertEqual(afternoon.startMS, later.startMS + 2_000)
        XCTAssertEqual(afternoon.endMS, later.startMS + 5_000)
        // Offsets outside the chunk are pulled back in, and blank text is dropped.
        let clamped = try store.segments(onDay: "2026-12-03")
        XCTAssertEqual(clamped.map(\.text), ["偏得太远的被拉回到块内"])
        XCTAssertEqual(clamped[0].startMS, yesterday.startMS)
        XCTAssertEqual(clamped[0].endMS, yesterday.startMS + chunkDuration)
        XCTAssertEqual(try store.transcript(chunkID: earlier.id)?.engine, "speechTranscriber")
        XCTAssertEqual(try store.transcript(chunkID: earlier.id)?.elapsedMS, 600)
        XCTAssertEqual(events.items, [
            .finished(chunkID: yesterday.id, state: .done, sentences: 1),
            .finished(chunkID: earlier.id, state: .done, sentences: 2),
            .finished(chunkID: later.id, state: .done, sentences: 1),
        ])
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 0)
    }

    func testSilentChunkKeepsItsAudioUnlessAskedOtherwise() async throws {
        let quiet = try insert("143000")
        let queue = await makeQueue([:])
        await queue.run()
        XCTAssertEqual(try store.transcript(chunkID: quiet.id)?.state, .empty)
        XCTAssertEqual(try store.chunk(id: quiet.id)?.audioState, .kept)
        XCTAssertTrue(FileManager.default.fileExists(atPath: quiet.filePath))
        XCTAssertEqual(events.items, [.finished(chunkID: quiet.id, state: .empty, sentences: 0)])

        let another = try insert("150000")
        await queue.setDeletesSilentAudio(true)
        await queue.run()
        XCTAssertEqual(try store.chunk(id: another.id)?.audioState, .expired)
        XCTAssertFalse(FileManager.default.fileExists(atPath: another.filePath))
    }

    func testAFailingRunStopsEarlyAndFailedChunksCanBeTriedAgain() async throws {
        let first = try insert("143000")
        let second = try insert("143500")
        let third = try insert("150000")
        let queue = await makeQueue([
            "143000.caf": .failure(FakeTranscriber.Refused()),
            "143500.caf": .failure(FakeTranscriber.Refused()),
        ])

        await queue.run()

        // Two refusals in a row look like a cause that will not fix itself; the third waits.
        XCTAssertEqual(transcriber.calls, ["143000.caf", "143500.caf"])
        XCTAssertEqual(try store.transcript(chunkID: first.id)?.state, .failed)
        XCTAssertEqual(try store.transcript(chunkID: second.id)?.error, "语言包没装")
        XCTAssertNil(try store.transcript(chunkID: third.id))
        XCTAssertEqual(events.items, [
            .failed(chunkID: first.id, reason: "语言包没装"),
            .failed(chunkID: second.id, reason: "语言包没装"),
        ])
        var pending = await queue.pendingCount()
        XCTAssertEqual(pending, 3)

        await queue.retryFailed()
        pending = await queue.pendingCount()
        XCTAssertEqual(pending, 3)
        await queue.run()
        XCTAssertEqual(transcriber.calls, ["143000.caf", "143500.caf", "143000.caf", "143500.caf"])
    }

    func testAGoodChunkBetweenFailuresKeepsTheRunGoing() async throws {
        try insert("143000")
        try insert("143500")
        try insert("150000")
        let queue = await makeQueue([
            "143000.caf": .failure(FakeTranscriber.Refused()),
            "150000.caf": .failure(FakeTranscriber.Refused()),
        ])

        await queue.run()

        XCTAssertEqual(transcriber.calls, ["143000.caf", "143500.caf", "150000.caf"])
    }

    func testChunkWhoseFileIsGoneFailsWithoutBotheringTheEngine() async throws {
        let chunk = try insert("143000")
        try FileManager.default.removeItem(at: chunk.fileURL)
        let queue = await makeQueue([:])

        await queue.run()

        XCTAssertTrue(transcriber.calls.isEmpty)
        XCTAssertEqual(try store.transcript(chunkID: chunk.id)?.state, .failed)
        XCTAssertEqual(events.items, [.failed(chunkID: chunk.id, reason: "录音文件不在了")])
    }

    func testAChunkArrivingDuringARunIsPickedUpByThatRun() async throws {
        try insert("143000")
        let queue = await makeQueue([:])
        await transcriber.gate.close()
        let run = Task { await queue.run() }
        // Hold the run inside its first chunk, and add another one meanwhile.
        while transcriber.calls.isEmpty {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try insert("150000")
        await transcriber.gate.open()
        await run.value

        XCTAssertEqual(transcriber.calls, ["143000.caf", "150000.caf"])
    }

    func testFailedChunksDoNotCauseSpinLoopInUntranscribedCountOrRunReturnValue() async throws {
        try insert("143000")
        try insert("143500")
        try insert("150000")
        let queue = await makeQueue([
            "143000.caf": .failure(FakeTranscriber.Refused()),
            "143500.caf": .failure(FakeTranscriber.Refused()),
        ])

        let hitLimitFirst = await queue.run()
        XCTAssertTrue(hitLimitFirst, "two consecutive failures must signal hitFailureLimit")
        let untranscribedAfterFirst = await queue.untranscribedCount()
        let pendingAfterFirst = await queue.pendingCount()
        XCTAssertEqual(untranscribedAfterFirst, 1, "only the third untouched chunk remains untranscribed")
        XCTAssertEqual(pendingAfterFirst, 3, "pendingCount still includes failed + untouched")

        // When only failed chunks remain, untranscribedCount must be 0 so UI kick() never spins.
        let hitLimitSecond = await queue.run()
        XCTAssertFalse(hitLimitSecond)
        let untranscribedAfterSecond = await queue.untranscribedCount()
        let pendingAfterSecond = await queue.pendingCount()
        XCTAssertEqual(untranscribedAfterSecond, 0)
        XCTAssertEqual(pendingAfterSecond, 2)
    }
}
