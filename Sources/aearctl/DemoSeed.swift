import AearAudio
import AearCore
import AVFoundation
import Foundation

/// `aearctl demo-seed --data-dir <folder> [--audio]`: fills a *separate* data folder with
/// made-up conversations over the last week, so the UI can be looked at with realistic content.
/// With `--audio`, every line is spoken by a macOS voice (one voice per person) and the chunks
/// are real files, so playback and voice matching can be tried. Refuses the real data folder.
func demoSeed() -> Int32 {
    guard let path = arguments.value("--data-dir") else {
        print("用法：aearctl demo-seed --data-dir <空的演示数据目录>")
        return 2
    }
    let dataDir = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    let withAudio = arguments.flag("--audio")
    let real = StorageLayout.applicationSupportDirectory.standardizedFileURL
    guard dataDir.path != real.path else {
        print("拒绝写入真实数据目录：\(real.path)")
        return 2
    }
    do {
        try? FileManager.default.removeItem(at: dataDir)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        let store = try Store(url: dataDir.appendingPathComponent("aear.sqlite3"))

        var settings = AppSettings()
        settings.startRecordingAtLaunch = false
        try SettingsStore(store: store).save(settings)

        let now = DayTime.nowMS()
        let speakers = [
            SpeakerRecord(id: "me", name: "我", isSelf: true, updatedMS: now),
            SpeakerRecord(id: "zhangwei", name: "张伟", updatedMS: now),
            SpeakerRecord(id: "lina", name: "李娜", updatedMS: now),
            SpeakerRecord(id: "wangqiang", name: "王强", updatedMS: now),
        ]
        for speaker in speakers { try store.upsertSpeaker(speaker) }

        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        var chunkCount = 0, sentenceCount = 0
        for (dayOffset, scenes) in DemoScript.days.enumerated() {
            guard let day = calendar.date(byAdding: .day, value: -dayOffset, to: today) else { continue }
            let dayStart = DayTime.milliseconds(of: day)
            for scene in scenes {
                var cursor = dayStart + Int64(scene.hour * 3_600_000 + scene.minute * 60_000)
                // Today's scenes must not lie in the future.
                if cursor > now - 60_000 { continue }
                let sceneStart = cursor
                let dayKey = DayTime.dayKey(forMS: sceneStart)
                let fileURL = dataDir.appendingPathComponent("Recordings/\(dayKey)/\(DayTime.chunkFileStem(forMS: sceneStart)).caf")
                var segments: [(Int64, Int64, DemoLine)] = []
                var audio: [Float] = []
                for line in scene.lines {
                    let length: Int64
                    if withAudio, let samples = DemoVoice.speak(line.text, speaker: line.speaker) {
                        audio += [Float](repeating: 0, count: 3_200)  // 200 ms lead-in
                        audio += samples
                        audio += [Float](repeating: 0, count: line.gapAfterMS * 16)
                        length = Int64(samples.count / 16) + 200
                    } else {
                        length = Int64(max(1_500, line.text.count * 260))
                    }
                    segments.append((cursor + (withAudio ? 200 : 0), cursor + length, line))
                    cursor += length + Int64(line.gapAfterMS)
                }
                var duration = max(cursor - sceneStart, withAudio ? 1_000 : 30_000)
                var state = AudioState.missing
                if withAudio, !audio.isEmpty, DemoVoice.write(audio, to: fileURL) {
                    state = .kept
                    duration = Int64(audio.count / 16)
                }
                var chunk = ChunkRecord(
                    startMS: sceneStart, durationMS: duration, day: dayKey,
                    filePath: fileURL.path, byteCount: duration * 32, deviceName: "演示麦克风", audioState: state
                )
                try store.insertChunk(&chunk)
                // Today and yesterday come labelled; older days are left for labelling by hand.
                let labelled = dayOffset < 2
                let records = segments.map { start, end, line in
                    SegmentRecord(chunkID: chunk.id, startMS: start, endMS: end, day: dayKey, text: line.text,
                                  speakerID: labelled ? line.speaker : nil,
                                  speakerLabel: labelled ? speakers.first { $0.id == line.speaker }?.name : nil)
                }
                try store.recordTranscript(
                    TranscriptRecord(chunkID: chunk.id, state: .done, engine: "speechTranscriber", elapsedMS: 900, finishedMS: now),
                    segments: records
                )
                chunkCount += 1
                sentenceCount += records.count
            }
        }
        print("演示数据已写入 \(dataDir.path)：\(DemoScript.days.count) 天，\(chunkCount) 段对话，\(sentenceCount) 句")
        return 0
    } catch {
        print("写入演示数据失败：\(error.localizedDescription)")
        return 1
    }
}

struct DemoLine {
    var speaker: String?
    var text: String
    var gapAfterMS: Int = 600
}

struct DemoScene {
    var hour: Int
    var minute: Int
    var lines: [DemoLine]
}

enum DemoScript {
    private static func l(_ speaker: String?, _ text: String, gap: Int = 600) -> DemoLine {
        DemoLine(speaker: speaker, text: text, gapAfterMS: gap)
    }

    /// Index 0 is today, 1 yesterday, and so on.
    static let days: [[DemoScene]] = [
        [
            DemoScene(hour: 9, minute: 32, lines: [
                l("zhangwei", "早，今天站会先过一下上周的线上问题。"),
                l("me", "好，崩溃率那个我看过了，主要集中在导出那一块。"),
                l("zhangwei", "是新版本才有的吗？"),
                l("me", "对，周四发版以后才出现，应该是文件权限那里没判断。"),
                l("lina", "那我今天先把复现步骤整理出来，下午给你。"),
                l("me", "可以，复现出来我这边当天就能修。"),
                l("zhangwei", "第二件事，设置页的设计稿昨天更新了，大家有空看一眼。"),
                l("lina", "我看了，存储位置那块改成了卡片，感觉清楚很多。"),
                l("me", "那我把磁盘告警的提示也放进那张卡片里。", gap: 900),
                l("zhangwei", "行，那就这样，散会。"),
            ]),
            DemoScene(hour: 11, minute: 5, lines: [
                l("wangqiang", "客户那边说演示提前到下周三了。"),
                l("me", "下周三？那数据导出和权限必须这周做完。"),
                l("wangqiang", "对，他们最关心的是能不能按天导出给法务看。"),
                l("me", "按天导出现在已经有了，就是格式要再确认一下，要 Markdown 还是表格。"),
                l("wangqiang", "我问一下，估计两种都要。"),
                l("me", "那我先把两种都做出来，演示的时候让他们选。"),
            ]),
            DemoScene(hour: 14, minute: 20, lines: [
                l("lina", "复现步骤发你了，换成外接硬盘以后导出就会失败。"),
                l("me", "收到，我猜是沙盒的书签没续上，我先看一下日志。"),
                l("lina", "另外拔掉硬盘再插回来，录音会不会断？"),
                l("me", "不会，拔掉的时候先写到暂存目录，插回来以后自动搬过去。"),
                l("lina", "那挺好，我回头把这个也写进测试用例。"),
            ]),
            DemoScene(hour: 15, minute: 48, lines: [
                l("me", "妈，我这周末回去，周六中午到。"),
                l(nil, "好啊，想吃什么？我提前去买菜。"),
                l("me", "红烧肉吧，再来个清蒸鱼。"),
                l(nil, "行，路上注意安全，到了给我打电话。"),
            ]),
            DemoScene(hour: 16, minute: 30, lines: [
                l("me", "提醒一下自己，明天上午十点前把导出的修复提交了。"),
                l("me", "还有，周五之前要把发票报销单交给财务。"),
            ]),
        ],
        [
            DemoScene(hour: 10, minute: 0, lines: [
                l("zhangwei", "这周的目标定一下，转写的准确率要再提一提。"),
                l("me", "主要问题是蓝牙麦克风收音太小，句子容易断得很碎。"),
                l("zhangwei", "能不能在软件里补？"),
                l("me", "可以加一层人声检测，没人说话的块直接跳过，还能顺便把噪声里编出来的字去掉。"),
                l("lina", "那切块的时候能不能别把一句话切成两半？"),
                l("me", "可以，到点以后等一个停顿再切，最多多等二十秒。"),
            ]),
            DemoScene(hour: 13, minute: 15, lines: [
                l("wangqiang", "中午吃什么？"),
                l("me", "楼下那家面馆吧，上次的牛肉面还不错。"),
                l("wangqiang", "走，叫上张伟。"),
            ]),
            DemoScene(hour: 17, minute: 40, lines: [
                l("lina", "今天的测试跑完了，一百二十二个用例全过。"),
                l("me", "好，那我晚上把安装包打出来。"),
            ]),
        ],
        [
            DemoScene(hour: 9, minute: 45, lines: [
                l("me", "上午先把搜索页的筛选做完，按天数和说话人筛。"),
                l("zhangwei", "说话人现在是手动标的吧？"),
                l("me", "对，先手动标，后面再接本地的声纹模型。"),
            ]),
            DemoScene(hour: 15, minute: 10, lines: [
                l("lina", "Agent Skill 导出以后，ZCode 能直接读到今天的转写吗？"),
                l("me", "能，Skill 里带了一个查询脚本，按天读 transcript.json。"),
                l("lina", "那我试一下让它帮我总结今天的会。"),
            ]),
        ],
        [
            DemoScene(hour: 11, minute: 30, lines: [
                l("wangqiang", "合同那边法务回复了，数据必须留在本机。"),
                l("me", "没问题，转写全在本机做，不上传。"),
                l("wangqiang", "保留多久可以设置吗？"),
                l("me", "可以，录音按天数自动清理，文字一直保留。"),
            ]),
        ],
        [
            DemoScene(hour: 20, minute: 5, lines: [
                l("me", "周末计划：周六上午去健身房，下午整理书房。"),
                l("me", "周日约了老同学吃饭，记得订位子。"),
            ]),
        ],
        [
            DemoScene(hour: 10, minute: 20, lines: [
                l("zhangwei", "这个版本的发布说明谁来写？"),
                l("lina", "我来吧，改动点你们在群里列一下。"),
                l("me", "我这边是录音抗崩溃和启动时补压，晚点发群里。"),
            ]),
            DemoScene(hour: 16, minute: 0, lines: [
                l("me", "牙医改到下周二下午三点了，别忘了。"),
            ]),
        ],
    ]
}

/// One macOS voice per demo person, rendered at A-ear's own format (16 kHz mono).
enum DemoVoice {
    static func voice(for speaker: String?) -> String {
        switch speaker {
        case "me": return "Eddy (中文（中国大陆）)"
        case "zhangwei": return "Reed (中文（中国大陆）)"
        case "lina": return "Tingting"
        case "wangqiang": return "Rocko (中文（中国大陆）)"
        default: return "Grandma (中文（中国大陆）)"
        }
    }

    static func speak(_ text: String, speaker: String?) -> [Float]? {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("aear-demo-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: temp) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        process.arguments = ["-v", voice(for: speaker), "-o", temp.path, "--file-format=WAVE", "--data-format=LEI16@16000", text]
        do { try process.run() } catch { return nil }
        process.waitUntilExit()
        guard process.terminationStatus == 0, let file = try? AVAudioFile(forReading: temp),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buffer)) != nil, let channel = buffer.floatChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    static func write(_ samples: [Float], to url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let file = try AVAudioFile(forWriting: url, settings: AudioSettings.liveSettings,
                                       commonFormat: .pcmFormatFloat32, interleaved: false)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: AudioSettings.pcmFormat, frameCapacity: AVAudioFrameCount(samples.count)) else { return false }
            samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
            buffer.frameLength = AVAudioFrameCount(samples.count)
            try file.write(from: buffer)
            return true
        } catch {
            return false
        }
    }
}

/// `aearctl voiceprints [--data-dir <dir>] [--relink]`: extracts missing voiceprints with CAM++
/// and optionally recomputes automatic speaker labels.
func voiceprints() async -> Int32 {
    let dataDir = arguments.value("--data-dir").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? StorageLayout.applicationSupportDirectory
    do {
        let store = try Store(url: dataDir.appendingPathComponent("aear.sqlite3"))
        let linker = SpeakerLinker(store: store)
        let started = Date()
        let count = try await linker.makeMissingVoiceprints(limit: 1_000)
        let elapsed = String(format: "%.2f", Date().timeIntervalSince(started))
        print("提取声纹 \(count) 句，用时 \(elapsed)s（模型 \(VoiceprintService.modelName)）")
        if arguments.flag("--relink") {
            let changed = try await linker.relinkAll()
            print("重新匹配完成：更新 \(changed) 句")
            for day in try store.segmentDays() {
                let segs = try store.segments(onDay: day)
                let auto = segs.filter { $0.speakerSource == .auto }.count
                let suggested = segs.filter { $0.speakerSource == .suggested }.count
                let manual = segs.filter { $0.isManuallyLabelled }.count
                print("  \(day)：共 \(segs.count) 句（手动 \(manual)，自动 \(auto)，建议 \(suggested)）")
            }
        }
        return 0
    } catch {
        print("声纹处理失败：\(error.localizedDescription)")
        return 1
    }
}
