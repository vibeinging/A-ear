import AearCore
import Foundation
import Network
import XCTest

final class LanSecurityTests: XCTestCase {
    func testPairingCodeGenerateAndNormalize() {
        let code = LanSecurity.generatePairingCode()
        XCTAssertTrue(code.hasPrefix("AEAR-"))
        XCTAssertEqual(LanSecurity.normalizePairingCode(code), code)
        XCTAssertEqual(LanSecurity.normalizePairingCode(LanSecurity.pairingURI(for: code)), code)
        XCTAssertEqual(LanSecurity.normalizePairingCode(code.lowercased().replacingOccurrences(of: "-", with: " ")), code)
        XCTAssertNil(LanSecurity.normalizePairingCode("AEAR-1234"))
        XCTAssertNil(LanSecurity.normalizePairingCode("not-a-valid-code"))

        let fp = LanSecurity.fingerprint(for: code)
        XCTAssertEqual(fp.count, 4)
        XCTAssertTrue(fp.allSatisfy(\.isHexDigit))
        XCTAssertEqual(LanSecurity.serviceName(for: code), "A-ear-\(fp)")
    }

    func testAudioMagicByteValidation() {
        var m4a = Data([0x00, 0x00, 0x00, 0x18])
        m4a.append(Data("ftypM4A ".utf8))
        XCTAssertTrue(LanSecurity.isValidAudio(data: m4a, fileExtension: "m4a"))
        XCTAssertFalse(LanSecurity.isValidAudio(data: m4a, fileExtension: "wav"))
        XCTAssertFalse(LanSecurity.isValidAudio(data: m4a, fileExtension: "sh"))

        var caf = Data("caff".utf8)
        caf.append(Data(repeating: 0, count: 16))
        XCTAssertTrue(LanSecurity.isValidAudio(data: caf, fileExtension: "caf"))

        var wav = Data("RIFF".utf8)
        wav.append(Data([0, 0, 0, 0]))
        wav.append(Data("WAVE".utf8))
        XCTAssertTrue(LanSecurity.isValidAudio(data: wav, fileExtension: "wav"))

        let script = Data("#!/bin/sh\nrm -rf /\n".utf8)
        XCTAssertFalse(LanSecurity.isValidAudio(data: script, fileExtension: "m4a"))
        XCTAssertFalse(LanSecurity.isValidAudio(data: script, fileExtension: "sh"))
    }

    func testHMACSignatureVerification() {
        let code = LanSecurity.generatePairingCode()
        let body = Data("0123ftypM4A_payload".utf8)
        let sig = LanSecurity.signRequest(
            pairingCode: code,
            method: "POST",
            path: "/upload",
            timestamp: "1700000000",
            nonce: "0123456789abcdef0123456789abcdef",
            startMS: "1700000000000",
            durationMS: "300000",
            fileExt: "m4a",
            body: body
        )
        XCTAssertTrue(LanSecurity.verifySignature(sig, expected: sig))

        let tamperedBody = LanSecurity.signRequest(
            pairingCode: code,
            method: "POST",
            path: "/upload",
            timestamp: "1700000000",
            nonce: "0123456789abcdef0123456789abcdef",
            startMS: "1700000000000",
            durationMS: "300000",
            fileExt: "m4a",
            body: Data("0123ftypM4A_TAMPERED".utf8)
        )
        XCTAssertFalse(LanSecurity.verifySignature(sig, expected: tamperedBody))
    }

    func testTLSPSKHandshakeAllowsMatchingKeyAndRejectsWrongKey() throws {
        let serverCode = LanSecurity.generatePairingCode()
        let wrongCode = LanSecurity.generatePairingCode()
        let queue = DispatchQueue(label: "test.lan.tls-psk")

        let serverParams = LanSecurity.makeTLSParameters(pairingCode: serverCode)
        let listener = try NWListener(using: serverParams)
        let portReady = expectation(description: "listener ready")
        var boundPort: NWEndpoint.Port?
        listener.stateUpdateHandler = { state in
            if case .ready = state {
                boundPort = listener.port
                portReady.fulfill()
            }
        }
        listener.newConnectionHandler = { conn in
            conn.start(queue: queue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 1024) { data, _, _, _ in
                if let data {
                    conn.send(content: data, completion: .contentProcessed { _ in conn.cancel() })
                }
            }
        }
        listener.start(queue: queue)
        defer { listener.cancel() }

        wait(for: [portReady], timeout: 5)
        let port = try XCTUnwrap(boundPort)

        // 1. Matching PSK must succeed and echo encrypted payload.
        let echoOK = expectation(description: "matching PSK echoed")
        let goodConn = NWConnection(
            host: .ipv4(.loopback),
            port: port,
            using: LanSecurity.makeTLSParameters(pairingCode: serverCode)
        )
        goodConn.stateUpdateHandler = { state in
            if case .ready = state {
                goodConn.send(content: Data("ping".utf8), completion: .contentProcessed { _ in
                    goodConn.receive(minimumIncompleteLength: 4, maximumLength: 16) { data, _, _, _ in
                        if data == Data("ping".utf8) { echoOK.fulfill() }
                        goodConn.cancel()
                    }
                })
            }
        }
        goodConn.start(queue: queue)
        wait(for: [echoOK], timeout: 5)

        // 2. Wrong PSK must fail TLS handshake.
        let wrongFailed = expectation(description: "wrong PSK rejected")
        var didReject = false
        let badConn = NWConnection(
            host: .ipv4(.loopback),
            port: port,
            using: LanSecurity.makeTLSParameters(pairingCode: wrongCode)
        )
        badConn.stateUpdateHandler = { state in
            switch state {
            case .failed:
                if !didReject {
                    didReject = true
                    wrongFailed.fulfill()
                }
            case .waiting:
                // TLS alert on bad PSK may transition to waiting/failed.
                if !didReject {
                    didReject = true
                    wrongFailed.fulfill()
                    badConn.cancel()
                }
            default:
                break
            }
        }
        badConn.start(queue: queue)
        wait(for: [wrongFailed], timeout: 5)
    }

    func testLanChunkDeduplicator() {
        let base: Int64 = 1_700_000_000_000
        let macChunk1 = ChunkRecord(id: 1, startMS: base, durationMS: 300_000, day: "2026-12-05", filePath: "/a.m4a", byteCount: 100, deviceName: "DJI Mic")
        let macChunk2 = ChunkRecord(id: 2, startMS: base + 300_000, durationMS: 300_000, day: "2026-12-05", filePath: "/b.m4a", byteCount: 100, deviceName: "DJI Mic")
        let watchChunk = ChunkRecord(id: 3, startMS: base + 900_000, durationMS: 300_000, day: "2026-12-05", filePath: "/c.m4a", byteCount: 100, deviceName: "Apple Watch")
        let existing = [macChunk1, macChunk2, watchChunk]

        // 1. Idempotent retry of same Watch chunk -> duplicate
        let dup = LanChunkDeduplicator.evaluate(
            startMS: base + 900_500, durationMS: 300_000, deviceName: "Apple Watch", existingChunks: existing
        )
        XCTAssertEqual(dup, .duplicate(existingID: 3))

        // 2. Watch chunk spanning across two adjacent Mac chunks (100% covered) -> overlapped
        let fullOverlap = LanChunkDeduplicator.evaluate(
            startMS: base + 150_000, durationMS: 300_000, deviceName: "Apple Watch", existingChunks: existing
        )
        if case .overlapped(let ratio) = fullOverlap {
            XCTAssertGreaterThanOrEqual(ratio, 0.99)
        } else {
            XCTFail("Expected overlapped, got \(fullOverlap)")
        }

        // 3. Watch chunk partially overlapping Mac by only 30% -> accept (user left desk)
        let partial = LanChunkDeduplicator.evaluate(
            startMS: base + 510_000, durationMS: 300_000, deviceName: "Apple Watch", existingChunks: existing
        )
        XCTAssertEqual(partial, .accept)

        // 4. Completely outside Mac's recorded window -> accept
        let fresh = LanChunkDeduplicator.evaluate(
            startMS: base + 2_000_000, durationMS: 300_000, deviceName: "Apple Watch", existingChunks: existing
        )
        XCTAssertEqual(fresh, .accept)
    }

    func testICloudInboxDropAndConsumeDeletesCloudFiles() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("aear-icloud-test-\(UUID().uuidString)", isDirectory: true)
        let inbox = tmp.appendingPathComponent("Inbox", isDirectory: true)
        let macRoot = tmp.appendingPathComponent("MacRecordings", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Valid M4A magic bytes
        var m4a = Data([0x00, 0x00, 0x00, 0x18])
        m4a.append(Data("ftypM4A ".utf8))
        m4a.append(Data(repeating: 0xAA, count: 64))
        let src = tmp.appendingPathComponent("sample.m4a")
        try m4a.write(to: src)

        let startMS: Int64 = 1_765_000_000_000
        let dropped = ICloudInbox.drop(
            fileURL: src,
            startMS: startMS,
            durationMS: 60_000,
            deviceName: "Apple Watch",
            inboxOverride: inbox
        )
        XCTAssertTrue(dropped)

        let beforeDrain = try FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)
        XCTAssertEqual(beforeDrain.count, 2) // .m4a + .json

        let drained = ICloudInbox.drainReadyItems(
            destinationRoot: { _ in macRoot },
            inboxOverride: inbox
        )
        XCTAssertEqual(drained.count, 1)
        XCTAssertEqual(drained[0].deviceName, "Apple Watch")
        XCTAssertEqual(drained[0].startMS, startMS)
        XCTAssertTrue(FileManager.default.fileExists(atPath: drained[0].fileURL.path))

        // Cloud inbox must be empty after Mac consumes the item!
        let afterDrain = try FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)
        XCTAssertTrue(afterDrain.isEmpty)
    }

    func testDualTrackSpeakerAttributionPreservedThroughStore() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aear-dual-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try Store(url: dir.appendingPathComponent("index.sqlite"))
        var chunk = ChunkRecord(startMS: 1_700_000_000_000, durationMS: 60_000, day: "2026-12-06", filePath: "/tmp/dual.caf", byteCount: 100, deviceName: "Mic")
        try store.insertChunk(&chunk)

        let segs = [
            SegmentRecord(chunkID: chunk.id, startMS: 1_700_000_001_000, endMS: 1_700_000_003_000, day: "2026-12-06", text: "我这边没问题", speakerID: "spk_self", speakerLabel: "我", speakerSource: .auto),
            SegmentRecord(chunkID: chunk.id, startMS: 1_700_000_002_000, endMS: 1_700_000_005_000, day: "2026-12-06", text: "好的那我们周五上线", speakerLabel: "对方", speakerSource: .auto),
        ]
        try store.recordTranscript(
            TranscriptRecord(chunkID: chunk.id, state: .done, engine: "speechTranscriber", elapsedMS: 100, finishedMS: 1_700_000_060_000),
            segments: segs
        )
        let loaded = try store.segments(onDay: "2026-12-06")
        XCTAssertEqual(loaded.count, 2)
        XCTAssertEqual(loaded[0].speakerID, "spk_self")
        XCTAssertEqual(loaded[0].speakerLabel, "我")
        XCTAssertEqual(loaded[0].speakerSource, .auto)
        XCTAssertEqual(loaded[1].speakerLabel, "对方")
        XCTAssertEqual(loaded[1].speakerSource, .auto)
    }

    func testNotesInsertQuerySearchAndDelete() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aear-notes-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try Store(url: dir.appendingPathComponent("index.sqlite"))
        var n1 = NoteRecord(createdMS: 1_765_000_000_000, day: "2026-12-06", text: "架构评审结论：优先做双轨分声道")
        var n2 = NoteRecord(createdMS: 1_765_000_060_000, day: "2026-12-06", text: "会后跟进上线时间", conversationStartMS: 1_765_000_000_000)
        try store.insertNote(&n1)
        try store.insertNote(&n2)
        XCTAssertGreaterThan(n1.id, 0)
        XCTAssertGreaterThan(n2.id, n1.id)

        let dayNotes = try store.notes(onDay: "2026-12-06")
        XCTAssertEqual(dayNotes.count, 2)
        XCTAssertEqual(dayNotes[1].conversationStartMS, 1_765_000_000_000)

        let found = try store.searchNotes(matching: "双轨")
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found[0].id, n1.id)

        try store.deleteNote(id: n1.id)
        XCTAssertEqual(try store.notes(onDay: "2026-12-06").count, 1)
    }

    func testRecordingScheduleAndSilentAudioDefault() throws {
        // Default deleteSilentAudio must now be true
        let defaults = AppSettings()
        XCTAssertTrue(defaults.deleteSilentAudio)

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!

        func makeDate(year: Int, month: Int, day: Int, hour: Int, minute: Int) -> Date {
            cal.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
        }

        // Workdays 09:00 - 20:00 (2026-12-07 is Monday, 2026-12-06 is Sunday)
        let workSchedule = RecordingSchedule(enabled: true, weekdays: RecordingSchedule.workdays, startMinutes: 9 * 60, endMinutes: 20 * 60)
        XCTAssertEqual(workSchedule.summaryText, "工作日 09:00 – 20:00")
        XCTAssertFalse(workSchedule.isActive(at: makeDate(year: 2026, month: 12, day: 7, hour: 8, minute: 59), calendar: cal))
        XCTAssertTrue(workSchedule.isActive(at: makeDate(year: 2026, month: 12, day: 7, hour: 9, minute: 0), calendar: cal))
        XCTAssertTrue(workSchedule.isActive(at: makeDate(year: 2026, month: 12, day: 7, hour: 19, minute: 59), calendar: cal))
        XCTAssertFalse(workSchedule.isActive(at: makeDate(year: 2026, month: 12, day: 7, hour: 20, minute: 0), calendar: cal))
        // Sunday is off
        XCTAssertFalse(workSchedule.isActive(at: makeDate(year: 2026, month: 12, day: 6, hour: 14, minute: 0), calendar: cal))

        // Overnight schedule (Monday 22:00 - Tuesday 02:00)
        let night = RecordingSchedule(enabled: true, weekdays: [2], startMinutes: 22 * 60, endMinutes: 2 * 60)
        XCTAssertTrue(night.isActive(at: makeDate(year: 2026, month: 12, day: 7, hour: 23, minute: 30), calendar: cal))
        XCTAssertTrue(night.isActive(at: makeDate(year: 2026, month: 12, day: 8, hour: 1, minute: 15), calendar: cal))
        XCTAssertFalse(night.isActive(at: makeDate(year: 2026, month: 12, day: 8, hour: 2, minute: 0), calendar: cal))
    }
}
