import AVFoundation
import AearAudio
import AearCore
import Foundation
import Network
import XCTest

final class EndToEndFeatureTests: XCTestCase {
    func testLanSyncServerEndToEndSecurityAndUpload() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("aear-e2e-lan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let pairingCode = LanSecurity.generatePairingCode()
        let readyExp = expectation(description: "server ready")
        let chunkExp = expectation(description: "chunk received")
        var serverPort: UInt16 = 0
        var receivedChunk: LanSyncServer.IncomingChunk?

        let server = LanSyncServer(
            pairingCode: pairingCode,
            advertiseBonjour: false,
            isRecordingProvider: { true },
            destinationRoot: { _ in tmp.appendingPathComponent("lan-recv", isDirectory: true) },
            onChunk: { chunk in
                receivedChunk = chunk
                chunkExp.fulfill()
            }
        )
        server.start { port in
            serverPort = port
            readyExp.fulfill()
        }
        defer { server.stop() }
        wait(for: [readyExp], timeout: 5)
        XCTAssertGreaterThan(serverPort, 0)

        func sendTLS(code: String, payload: Data) -> String? {
            let q = DispatchQueue(label: "e2e.tls")
            let sem = DispatchSemaphore(value: 0)
            var out: String?
            let conn = NWConnection(
                host: .ipv4(.loopback),
                port: NWEndpoint.Port(rawValue: serverPort)!,
                using: LanSecurity.makeTLSParameters(pairingCode: code)
            )
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.send(content: payload, completion: .contentProcessed { err in
                        if err != nil { conn.cancel(); sem.signal(); return }
                        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                            out = data.map { String(decoding: $0, as: UTF8.self) }
                            conn.cancel()
                            sem.signal()
                        }
                    })
                case .failed, .cancelled:
                    sem.signal()
                default:
                    break
                }
            }
            conn.start(queue: q)
            _ = sem.wait(timeout: .now() + 4)
            return out
        }

        // 1. Authenticated GET /health reports recording:true
        let health = sendTLS(code: pairingCode, payload: Data("GET /health HTTP/1.1\r\nHost: aear.local\r\nConnection: close\r\n\r\n".utf8))
        XCTAssertEqual(health?.contains("\"recording\":true"), true)

        // 2. Valid M4A upload with HMAC-SHA256 succeeds (200 OK)
        var validM4A = Data([0x00, 0x00, 0x00, 0x18])
        validM4A.append(Data("ftypM4A ".utf8))
        validM4A.append(Data(repeating: 0x55, count: 256))
        let ts = String(Int64(Date().timeIntervalSince1970))
        let nonce1 = "0123456789abcdef0123456789abcdef"
        let startMS = String(DayTime.nowMS())
        let durMS = "60000"
        let sig1 = LanSecurity.signRequest(
            pairingCode: pairingCode, method: "POST", path: "/upload",
            timestamp: ts, nonce: nonce1, startMS: startMS, durationMS: durMS, fileExt: "m4a", body: validM4A
        )
        var uploadReq = Data([
            "POST /upload HTTP/1.1",
            "Host: aear.local",
            "Content-Length: \(validM4A.count)",
            "X-Start-MS: \(startMS)",
            "X-Duration-MS: \(durMS)",
            "X-Device: Apple%20Watch",
            "X-File-Ext: m4a",
            "X-Timestamp: \(ts)",
            "X-Nonce: \(nonce1)",
            "X-Signature: \(sig1)",
            "Connection: close",
            "",
            "",
        ].joined(separator: "\r\n").utf8)
        uploadReq.append(validM4A)

        let upResp = sendTLS(code: pairingCode, payload: uploadReq)
        XCTAssertEqual(upResp?.contains("200 OK"), true)
        wait(for: [chunkExp], timeout: 3)
        XCTAssertEqual(receivedChunk?.deviceName, "Apple Watch")

        // 3. Replay attack (same nonce) rejected with 401 replay
        let replayResp = sendTLS(code: pairingCode, payload: uploadReq)
        XCTAssertEqual(replayResp?.contains("401 Unauthorized"), true)
        XCTAssertEqual(replayResp?.contains("replay"), true)

        // 4. Shell script masquerading as .m4a rejected with 415 audio_format
        let fakeScript = Data("#!/bin/sh\necho pwned\n".utf8)
        let nonce2 = "fedcba9876543210fedcba9876543210"
        let sig2 = LanSecurity.signRequest(
            pairingCode: pairingCode, method: "POST", path: "/upload",
            timestamp: ts, nonce: nonce2, startMS: startMS, durationMS: durMS, fileExt: "m4a", body: fakeScript
        )
        var badReq = Data([
            "POST /upload HTTP/1.1",
            "Host: aear.local",
            "Content-Length: \(fakeScript.count)",
            "X-Start-MS: \(startMS)",
            "X-Duration-MS: \(durMS)",
            "X-Device: Apple%20Watch",
            "X-File-Ext: m4a",
            "X-Timestamp: \(ts)",
            "X-Nonce: \(nonce2)",
            "X-Signature: \(sig2)",
            "Connection: close",
            "",
            "",
        ].joined(separator: "\r\n").utf8)
        badReq.append(fakeScript)
        let badResp = sendTLS(code: pairingCode, payload: badReq)
        XCTAssertEqual(badResp?.contains("415 Unsupported Media Type"), true)
    }

    func testDualTrackStereoWriteCompressAndSplitIsolation() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("aear-e2e-dual-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let liveURL = tmp.appendingPathComponent("120000.pcm.caf")
        let writer = try ChunkWriter(url: liveURL, channels: 2)
        let frames: AVAudioFrameCount = 16000
        let stereoBuf = AVAudioPCMBuffer(pcmFormat: AudioSettings.stereoPCMFormat, frameCapacity: frames)!
        stereoBuf.frameLength = frames
        let leftPtr = stereoBuf.floatChannelData![0]
        let rightPtr = stereoBuf.floatChannelData![1]
        for i in 0..<Int(frames) {
            let t = Float(i) / 16000.0
            leftPtr[i] = 0.5 * sin(2 * .pi * 440 * t) // Left = Mic
            rightPtr[i] = 0.0                          // Right = System silence
        }
        try writer.write(stereoBuf)
        _ = writer.close()

        let compressedURL = try ChunkTranscoder.compress(liveURL: liveURL)
        let compressedFile = try AVAudioFile(forReading: compressedURL)
        XCTAssertEqual(compressedFile.processingFormat.channelCount, 2)

        let (splitL, splitR, durationMS) = try SpeechEngine.splitStereoTracks(fileURL: compressedURL)
        defer {
            try? FileManager.default.removeItem(at: splitL)
            try? FileManager.default.removeItem(at: splitR)
        }
        XCTAssertGreaterThanOrEqual(durationMS, 950)

        func rms(of url: URL) throws -> Float {
            let f = try AVAudioFile(forReading: url)
            let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length))!
            try f.read(into: buf)
            let ptr = buf.floatChannelData![0]
            var sum: Float = 0
            for i in 0..<Int(buf.frameLength) { sum += ptr[i] * ptr[i] }
            return sqrt(sum / max(Float(buf.frameLength), 1))
        }
        let rmsL = try rms(of: splitL)
        let rmsR = try rms(of: splitR)
        XCTAssertGreaterThan(rmsL, 0.25)
        XCTAssertLessThan(rmsR, 0.02)
    }

    func testMeetingDetectorLiveCoreAudioScan() {
        _ = MeetingDetector.detectActiveMeeting()
        XCTAssertEqual(MeetingApp.match(bundleID: "com.tencent.xinWeChat", executablePath: "/Applications/WeChat.app/Contents/MacOS/WeChat"), .weChat)
        XCTAssertEqual(MeetingApp.match(bundleID: "com.tencent.xinWeChat.xplayer", executablePath: "/Applications/WeChat.app/Contents/MacOS/XPlayer.app/Contents/MacOS/XPlayer"), .weChat)
        XCTAssertEqual(MeetingApp.match(bundleID: "com.tencent.flue.WeChatAppEx", executablePath: "/Applications/WeChat.app/Contents/MacOS/WeChatAppEx.app/Contents/MacOS/WeChatAppEx"), .weChat)
    }

    func testSystemAudioMixerTracksNonZeroSignal() {
        let mixer = SystemAudioMixer()
        XCTAssertFalse(mixer.hasNonZeroAudio)
        mixer.setActive(true)

        let zeros: [Float] = [0, 0, 0, 0]
        zeros.withUnsafeBufferPointer { mixer.push($0.baseAddress!, count: $0.count) }
        XCTAssertFalse(mixer.hasNonZeroAudio)

        let tone: [Float] = [0.0, 0.25, -0.5, 0.1]
        tone.withUnsafeBufferPointer { mixer.push($0.baseAddress!, count: $0.count) }
        XCTAssertTrue(mixer.hasNonZeroAudio)
        XCTAssertEqual(mixer.recentPeak, 0.5, accuracy: 1e-4)

        mixer.setActive(false)
        XCTAssertFalse(mixer.hasNonZeroAudio)
    }

    func testAgentSkillPythonReadsVoiceAndQuickNotes() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("aear-e2e-skill-\(UUID().uuidString)", isDirectory: true)
        let dataDir = tmp.appendingPathComponent("data", isDirectory: true)
        let skillDir = tmp.appendingPathComponent("skill", isDirectory: true)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = try Store(url: dataDir.appendingPathComponent("aear.sqlite3"))
        var chunk = ChunkRecord(startMS: 1_765_000_000_000, durationMS: 60_000, day: "2026-12-06", filePath: "/tmp/x.caf", byteCount: 100, deviceName: "DJI Mic")
        try store.insertChunk(&chunk)
        try store.recordTranscript(
            TranscriptRecord(chunkID: chunk.id, state: .done, engine: "speechTranscriber", elapsedMS: 100, finishedMS: 1_765_000_060_000),
            segments: [SegmentRecord(chunkID: chunk.id, startMS: 1_765_000_001_000, endMS: 1_765_000_004_000, day: "2026-12-06", text: "明天上午十点评审新方案", speakerID: "spk_self", speakerLabel: "我", speakerSource: .auto)]
        )
        var note = NoteRecord(createdMS: 1_765_000_005_000, day: "2026-12-06", text: "记得带上双轨测试报告")
        try store.insertNote(&note)

        _ = try SkillExporter.export(to: skillDir, config: .init(dataDirectory: dataDir, recordingsDirectory: tmp))
        let pyScript = skillDir.appendingPathComponent("scripts/aear_read.py")

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = [pyScript.path, "--data-dir", dataDir.path, "read", "2026-12-06"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        try proc.run()
        proc.waitUntilExit()

        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(proc.terminationStatus, 0)
        XCTAssertTrue(output.contains("[我的速记] 记得带上双轨测试报告"), "Expected note in output: \(output)")
        XCTAssertTrue(output.contains("明天上午十点评审新方案"), "Expected voice transcript in output: \(output)")
    }

    func testChunkWriterBufferedFlushAndClosePreservesExactFrames() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("aear-writer-buf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let liveURL = tmp.appendingPathComponent("120000.pcm.caf")
        let writer = try ChunkWriter(url: liveURL, channels: 2)
        let fmt = AudioSettings.pcmFormat(channels: 2)
        let batchFrames: AVAudioFrameCount = 1_360 // ~85 ms @ 16 kHz
        var totalFramesWritten: Int64 = 0

        for step in 0..<45 { // ~3.825 s -> crosses 3 s auto-flush threshold + tail flush in close()
            let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: batchFrames))
            buf.frameLength = batchFrames
            let channels = try XCTUnwrap(buf.floatChannelData)
            for i in 0..<Int(batchFrames) {
                let sample = Float(sin(Double(step * Int(batchFrames) + i) * 0.05)) * 0.25
                channels[0][i] = sample
                channels[1][i] = -sample
            }
            try writer.write(buf)
            totalFramesWritten += Int64(batchFrames)
        }

        XCTAssertEqual(writer.framesWritten, totalFramesWritten)
        let byteCount = writer.close()
        XCTAssertGreaterThan(byteCount, 0)

        let readBack = try AVAudioFile(forReading: liveURL)
        XCTAssertEqual(readBack.processingFormat.channelCount, 2)
        XCTAssertEqual(readBack.length, totalFramesWritten)

        let compressed = try ChunkTranscoder.compress(liveURL: liveURL)
        let compressedFile = try AVAudioFile(forReading: compressed)
        XCTAssertEqual(compressedFile.processingFormat.channelCount, 2)
        XCTAssertGreaterThan(compressedFile.length, 0)
    }

    func testMeetingDetectorMatchesKnownAppsFast() {
        XCTAssertNil(MeetingApp.match(bundleID: "com.apple.Safari", executablePath: "/Applications/Safari.app/Contents/MacOS/Safari"))
        XCTAssertEqual(MeetingApp.match(bundleID: "com.tencent.xinWeChat", executablePath: ""), .weChat)
        XCTAssertEqual(MeetingApp.match(bundleID: "com.tencent.flue.WeChatAppEx", executablePath: ""), .weChat)
        XCTAssertEqual(MeetingApp.match(bundleID: "com.tencent.meeting", executablePath: ""), .tencentMeeting)
        _ = MeetingDetector.detectActiveMeeting()
    }

    func testSpeechEngineSupportsSFSpeechRecognizerFallback() async {
        let locale = Locale(identifier: "zh-CN")
        XCTAssertNotNil(SpeechEngine.makeSFSpeechRecognizer(for: locale))
        let status = await SpeechEngine.status(for: locale)
        XCTAssertTrue(status.sfSpeechRecognizer.supported)
        XCTAssertTrue(status.sfSpeechRecognizer.installed)
    }

    func testSFSpeechWindowSlicingSplitsLongContinuousSpeechAtPause() {
        let speech = [SpeechSpan(startMS: 1_000, endMS: 100_000)]
        let pauses = [
            PauseSpan(startMS: 38_000, endMS: 40_000),
            PauseSpan(startMS: 79_000, endMS: 81_000),
        ]
        let windows = SpeechEngine.buildSFSpeechWindows(
            speech: speech,
            pauses: pauses,
            durationMS: 120_000,
            skipsSilent: true,
            maxWindowMS: 45_000
        )
        XCTAssertEqual(windows.count, 3)
        XCTAssertEqual(windows[0].startMS, 700)
        XCTAssertEqual(windows[0].endMS, 39_000)
        XCTAssertEqual(windows[1].startMS, 39_000)
        XCTAssertEqual(windows[1].endMS, 80_000)
        XCTAssertEqual(windows[2].startMS, 80_000)
        XCTAssertEqual(windows[2].endMS, 100_400)
        for win in windows {
            XCTAssertLessThanOrEqual(win.endMS - win.startMS, 45_000)
        }
    }

    func testSFSpeechRecognitionGateSuspendsAndResumesLiveSession() async {
        final class EventLog: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []
            func append(_ item: String) {
                lock.lock()
                items.append(item)
                lock.unlock()
            }
            var snapshot: [String] {
                lock.lock()
                defer { lock.unlock() }
                return items
            }
        }

        let log = EventLog()
        let sessionID = UUID()
        let initial = await SFSpeechRecognitionGate.shared.registerLiveSession(id: sessionID) { suspended in
            log.append(suspended ? "suspend" : "resume")
        }
        XCTAssertFalse(initial)
        defer {
            Task { await SFSpeechRecognitionGate.shared.unregisterLiveSession(id: sessionID) }
        }

        let value = await SFSpeechRecognitionGate.shared.withBatchPriority {
            log.append("batch")
            return 42
        }
        XCTAssertEqual(value, 42)
        XCTAssertEqual(log.snapshot, ["suspend", "batch", "resume"])
    }

    func testVoiceprintServiceIsolatesStereoChannels() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aear-stereo-vp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("stereo.caf")
        let stereoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 2, interleaved: false)!
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let frames: AVAudioFrameCount = 1_600
        let buf = AVAudioPCMBuffer(pcmFormat: stereoFormat, frameCapacity: frames)!
        buf.frameLength = frames
        let channels = buf.floatChannelData!
        for i in 0..<Int(frames) {
            channels[0][i] = 0.5
            channels[1][i] = -0.25
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            try file.write(from: buf)
        }

        let left = try VoiceprintService.readChannel16k(url, channelIndex: 0)
        let right = try VoiceprintService.readChannel16k(url, channelIndex: 1)
        XCTAssertEqual(left.count, Int(frames))
        XCTAssertEqual(right.count, Int(frames))
        let leftMean = left.reduce(0, +) / Float(left.count)
        let rightMean = right.reduce(0, +) / Float(right.count)
        XCTAssertEqual(leftMean, 0.5, accuracy: 0.01)
        XCTAssertEqual(rightMean, -0.25, accuracy: 0.01)
    }

    func testSpeechEngineParsesFramedWorkerJSONDespiteStdoutLogs() throws {
        let sample = FileTranscription(
            engine: .speechTranscriber,
            localeIdentifier: "zh-CN",
            durationMS: 12_000,
            elapsedMS: 850,
            segments: [
                TranscribedSegment(startMS: 1_000, endMS: 3_500, text: "今天先同步一下进度"),
            ],
            pauses: [],
            speech: [SpeechSpan(startMS: 1_000, endMS: 3_500)],
            skippedRecognition: false,
            droppedSegments: 0,
            details: []
        )
        let json = try String(decoding: JSONEncoder().encode(sample), as: UTF8.self)
        let rawStdout = """
        [11:38:41.877] [INFO] [FluidAudio.DownloadUtils] Host environment: macOS 26.3.1
        [11:38:41.900] [INFO] [FluidAudio.VadManager] VAD system initialized in 0.02s
        \(SpeechEngine.workerOutputPrefix)\(json)
        """
        let parsed = try SpeechEngine.parseWorkerOutput(Data(rawStdout.utf8))
        XCTAssertEqual(parsed, sample)
    }

    func testPreferredAutomaticInputProtectsBluetoothMusicWhenWiredMicAvailable() {
        let usbMic = InputDevice(
            id: "usb-1", uid: "usb-1", deviceID: 10,
            name: "MN108(0.0.3)", manufacturer: "Anker", transport: "USB", isDefault: false
        )
        let airPods = InputDevice(
            id: "bt-1", uid: "bt-1", deviceID: 20,
            name: "AirPods", manufacturer: "Apple", transport: "蓝牙", isDefault: true
        )
        let virtualDev = InputDevice(
            id: "virt-1", uid: "virt-1", deviceID: 30,
            name: "WeMeet Audio Device", manufacturer: "Tencent", transport: "虚拟", isDefault: false
        )

        // When Bluetooth headset becomes macOS default input, still keep wired USB mic to preserve A2DP stereo music.
        let pickedWithWired = AudioDevices.preferredAutomaticInput(from: [airPods, usbMic, virtualDev])
        XCTAssertEqual(pickedWithWired?.uid, "usb-1")

        // When Bluetooth headset is the ONLY physical mic, still use it instead of a virtual driver.
        let pickedBluetoothOnly = AudioDevices.preferredAutomaticInput(from: [airPods, virtualDev])
        XCTAssertEqual(pickedBluetoothOnly?.uid, "bt-1")

        // When a non-Bluetooth mic is already system default, respect it.
        let builtInDefault = InputDevice(
            id: "blt-1", uid: "blt-1", deviceID: 15,
            name: "MacBook Pro Microphone", manufacturer: "Apple", transport: "内置", isDefault: true
        )
        let pickedWiredDefault = AudioDevices.preferredAutomaticInput(from: [usbMic, builtInDefault])
        XCTAssertEqual(pickedWiredDefault?.uid, "blt-1")
    }

    func testMeetingDetectorIgnoresNonCallSystemDaemons() {
        XCTAssertTrue(MeetingDetector.isIgnoredSystemProcess(bundleID: "com.apple.CoreSpeech", executablePath: ""))
        XCTAssertTrue(MeetingDetector.isIgnoredSystemProcess(bundleID: "com.apple.assistantd", executablePath: ""))
        XCTAssertTrue(MeetingDetector.isIgnoredSystemProcess(bundleID: "systemsoundserverd", executablePath: "/usr/sbin/systemsoundserverd"))
        XCTAssertFalse(MeetingDetector.isIgnoredSystemProcess(bundleID: "com.apple.avconferenced", executablePath: ""))
        XCTAssertFalse(MeetingDetector.isIgnoredSystemProcess(bundleID: "com.google.Chrome.helper", executablePath: ""))
    }

    func testMeetingDetectorExcludesMediaAlertsAndIdleBrowsers() {
        // Music, video, and alert apps are excluded.
        let excludedMedia: [(String, String)] = [
            ("com.netease.163music", "/Applications/NeteaseMusic.app/Contents/MacOS/NeteaseMusic"),
            ("com.tencent.QQMusicMac", "/Applications/QQMusic.app/Contents/MacOS/QQMusic"),
            ("com.apple.Music", "/System/Applications/Music.app/Contents/MacOS/Music"),
            ("com.spotify.client", "/Applications/Spotify.app/Contents/MacOS/Spotify"),
            ("com.colliderli.iina", "/Applications/IINA.app/Contents/MacOS/IINA"),
            ("org.videolan.vlc", "/Applications/VLC.app/Contents/MacOS/VLC"),
            ("tv.danmaku.bili", "/Applications/Bilibili.app/Contents/MacOS/Bilibili"),
            ("cn.futu.Niuniu", "/Applications/FutuNiuniu.app/Contents/MacOS/FutuNiuniu"),
            ("systemsoundserverd", "/usr/sbin/systemsoundserverd"),
        ]
        for (bid, path) in excludedMedia {
            XCTAssertTrue(MeetingDetector.isExcludedMediaOrAlertProcess(bundleID: bid, executablePath: path), "Expected \(bid) to be excluded")
        }

        // Known call/meeting apps must NEVER be excluded.
        let callApps: [(String, String)] = [
            ("com.tencent.xinWeChat", "/Applications/WeChat.app/Contents/MacOS/WeChat"),
            ("com.tencent.meeting", "/Applications/TencentMeeting.app/Contents/MacOS/TencentMeeting"),
            ("com.bytedance.macos.feishu", "/Applications/Feishu.app/Contents/MacOS/Feishu"),
            ("com.tencent.qq", "/Applications/QQ.app/Contents/MacOS/QQ"),
            ("com.alibaba.DingTalkMac", "/Applications/DingTalk.app/Contents/MacOS/DingTalk"),
            ("us.zoom.xos", "/Applications/zoom.us.app/Contents/MacOS/zoom.us"),
            ("com.apple.avconferenced", "/usr/libexec/avconferenced"),
        ]
        for (bid, path) in callApps {
            XCTAssertFalse(MeetingDetector.isExcludedMediaOrAlertProcess(bundleID: bid, executablePath: path), "Call app \(bid) must never be excluded")
            XCTAssertFalse(MeetingDetector.isWebBrowserProcess(bundleID: bid, executablePath: path), "Call app \(bid) must never be treated as a browser")
        }

        // Browsers and WebKit GPU audio helpers match isWebBrowserProcess.
        let browsers: [(String, String)] = [
            ("com.google.Chrome", "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"),
            ("com.google.Chrome.helper", "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"),
            ("com.apple.Safari", "/Applications/Safari.app/Contents/MacOS/Safari"),
            ("com.apple.WebKit.GPU", "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.GPU.xpc/Contents/MacOS/com.apple.WebKit.GPU"),
            ("com.microsoft.edgemac", "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge"),
            ("company.thebrowser.Browser", "/Applications/Arc.app/Contents/MacOS/Arc"),
            ("org.mozilla.firefox", "/Applications/Firefox.app/Contents/MacOS/firefox"),
            ("com.brave.Browser", "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser"),
        ]
        for (bid, path) in browsers {
            XCTAssertTrue(MeetingDetector.isWebBrowserProcess(bundleID: bid, executablePath: path), "Expected \(bid) to be identified as a browser")
        }
        XCTAssertFalse(MeetingDetector.isWebBrowserProcess(bundleID: "com.tinyspeck.slackmacgap", executablePath: ""))
        XCTAssertFalse(MeetingDetector.isWebBrowserProcess(bundleID: "com.hnc.Discord", executablePath: ""))
    }

    func testDualTrackLeftChannelDropsSpeakerphoneEchoAndDistantMurmurs() {
        let right = [
            TranscribedSegment(startMS: 1_000, endMS: 4_200, text: "今天下午三点我们过一下会员数据方案")
        ]
        let left = [
            // 0: User close-talk opening -> keep
            TranscribedSegment(startMS: 0, endMS: 900, text: "喂你好能听到吗"),
            // 1: Acoustic echo from speakerphone (delayed ~120ms, high text similarity) -> drop as echo
            TranscribedSegment(startMS: 1_120, endMS: 4_300, text: "今天下午三点，我们过一下会员数据方案。"),
            // 2: User close-talk reply -> keep
            TranscribedSegment(startMS: 4_500, endMS: 6_200, text: "好没问题我准时参加"),
            // 3: Extreme distant background murmur (<= peak - 20 dB and < -42 dBFS) -> drop as distant noise
            TranscribedSegment(startMS: 6_800, endMS: 8_600, text: "隔壁远处很小声的闲聊"),
        ]
        let leftRMS: [Float?] = [-18.0, -29.0, -19.5, -45.5]

        let filtered = SpeechEngine.filterDualTrackLeftChannel(
            left: left,
            right: right,
            leftRMSDB: leftRMS
        )
        XCTAssertEqual(filtered.droppedEchoCount, 1)
        XCTAssertEqual(filtered.droppedDistantCount, 1)
        XCTAssertEqual(filtered.kept.map(\.text), ["喂你好能听到吗", "好没问题我准时参加"])
    }

    func testCallMicMuteZeroesLeftChannelWhilePreservingRightSystemAudio() throws {
        final class SyntheticMicSource: CaptureSource, @unchecked Sendable {
            let deviceName = "MN108(0.0.3)"
            let format = AudioSettings.pcmFormat
            private var handler: (@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)?

            func start(_ handler: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void) throws {
                self.handler = handler
            }

            func emitSine(frames: AVAudioFrameCount, frequency: Float, amplitude: Float) {
                guard let handler,
                      let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
                buf.frameLength = frames
                let ptr = buf.floatChannelData![0]
                for i in 0..<Int(frames) {
                    let t = Float(i) / Float(AudioSettings.sampleRate)
                    ptr[i] = amplitude * sin(2 * .pi * frequency * t)
                }
                handler(buf, AVAudioTime(hostTime: mach_absolute_time()))
            }

            func stop() {
                handler = nil
            }
        }

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("aear-e2e-micmute-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let recorder = AudioRecorder(options: .init(outputDirectory: tmp, chunkSeconds: 60))
        var sealed: SealedChunk?
        recorder.onEvent = { event in
            if case .chunkSealed(let chunk) = event {
                sealed = chunk
            }
        }

        // Simulate an active dual-track call with "闭麦听会" enabled.
        recorder.systemAudioMixer.setActive(true)
        recorder.isMicrophoneMuted = true

        let frames = 16_000
        var sysSamples = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            let t = Float(i) / Float(AudioSettings.sampleRate)
            sysSamples[i] = 0.55 * sin(2 * .pi * 880 * t)
        }
        sysSamples.withUnsafeBufferPointer { ptr in
            recorder.systemAudioMixer.push(ptr.baseAddress!, count: ptr.count)
        }

        let source = SyntheticMicSource()
        try recorder.start(using: source)
        // Loud office noise hitting the physical microphone while muted:
        source.emitSine(frames: AVAudioFrameCount(frames), frequency: 440, amplitude: 0.65)
        recorder.stop(waitForCompression: true)

        let chunk = try XCTUnwrap(sealed)
        let (splitL, splitR, _) = try SpeechEngine.splitStereoTracks(fileURL: chunk.fileURL)
        defer {
            try? FileManager.default.removeItem(at: splitL)
            try? FileManager.default.removeItem(at: splitR)
        }

        func rms(of url: URL) throws -> Float {
            let f = try AVAudioFile(forReading: url)
            let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length))!
            try f.read(into: buf)
            let ptr = buf.floatChannelData![0]
            var sum: Float = 0
            for i in 0..<Int(buf.frameLength) { sum += ptr[i] * ptr[i] }
            return sqrt(sum / max(Float(buf.frameLength), 1))
        }

        let leftRMS = try rms(of: splitL)
        let rightRMS = try rms(of: splitR)
        XCTAssertLessThan(leftRMS, 0.005, "Muted call mic channel must zero out office ambient noise")
        XCTAssertGreaterThan(rightRMS, 0.25, "Computer system audio channel must keep recording cleanly")
    }
}
