import AVFoundation
import AearAudio
import AearCore
import AppKit
import SwiftUI

/// Guided 8-second voiceprint enrollment sheet for "我" or any known speaker.
struct VoiceEnrollmentSheet: View {
    let speaker: SpeakerRecord
    @ObservedObject var recorder: RecorderController
    @ObservedObject var transcript: TranscriptController
    @Environment(\.dismiss) private var dismiss

    private enum Phase: Equatable {
        case ready
        case recording
        case processing
        case done(samplesAdded: Int, relinked: Int)
        case failed(String)
    }

    @State private var phase: Phase = .ready
    @State private var elapsed: Double = 0
    @State private var levels: [Float] = Array(repeating: 0.1, count: 18)
    @State private var enrollmentRecorder = VoiceEnrollmentRecorder()
    @State private var timer: Timer?
    @State private var wasMainRecording = false
    @State private var promptIndex = 0
    @State private var replaceExisting = true

    private var hasExistingEnrollments: Bool {
        (transcript.speakerSampleCounts[speaker.id]?.enrolled ?? 0) > 0
    }

    private let selfPrompts: [String] = [
        "“下午有空的时候把这周的安排核对一下，一会儿发你消息。”",
        "“今天先把重点事情处理完，剩下的留到明天早上再跟进。”",
        "“等会儿把资料整理完发到群里，中午一起吃个饭再接着看。”",
    ]

    private let targetSeconds: Double = 8.0
    private let minimumSeconds: Double = 3.0

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                SpeakerPill(speakerID: speaker.id, label: speaker.name)
                Text(speaker.isSelf ? "录入我的声音" : "录入说话人声纹")
                    .font(AearFont.cardTitle)
                Spacer()
                Button {
                    cancelAndClose()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            Text("请用平时自然说话的音量和语速，对着当前麦克风（\(recorder.displayedInputName)）自然说几句话约 8 秒（可参考下方示例，也可随意说话）：")
                .font(AearFont.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            GlassCard(cornerRadius: 12, padding: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(samplePrompt)
                        .font(AearFont.bodyMedium)
                        .lineSpacing(5)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if speaker.isSelf, phase != .processing {
                        HStack {
                            Spacer()
                            Button {
                                promptIndex = (promptIndex + 1) % selfPrompts.count
                            } label: {
                                Label("换一句", systemImage: "arrow.triangle.2.circlepath")
                                    .font(AearFont.meta)
                                    .foregroundStyle(AearTheme.cerulean)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            switch phase {
            case .ready:
                VStack(alignment: .leading, spacing: 10) {
                    if hasExistingEnrollments {
                        HStack(spacing: 8) {
                            Text("已有录入声纹")
                                .font(AearFont.meta)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Picker("", selection: $replaceExisting) {
                                Text("覆盖重录（推荐）").tag(true)
                                Text("追加新环境样本").tag(false)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 220)
                        }
                    }
                    HStack(spacing: 10) {
                        Image(systemName: "waveform")
                            .foregroundStyle(AearTheme.cerulean)
                        Text("声纹特征仅保存在本机数据库（192 维向量），不上传任何音频。")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                    }
                }

            case .recording:
                VStack(spacing: 12) {
                    HStack(spacing: 14) {
                        LiveWaveformView(levels: levels, isActive: true, barWidth: 3.5, spacing: 3, maxHeight: 34)
                        Spacer()
                        Text(String(format: "%.1fs / %.0fs", min(elapsed, targetSeconds), targetSeconds))
                            .font(AearFont.timer)
                            .foregroundStyle(AearTheme.coralAmber)
                    }
                    ProgressView(value: min(elapsed / targetSeconds, 1.0))
                        .tint(AearTheme.coralAmber)
                }
                .padding(14)
                .background(AearTheme.coralAmberSoft.opacity(0.45), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            case .processing:
                HStack(spacing: 12) {
                    ProgressView().controlSize(.regular)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("正在提取声纹特征…")
                            .font(AearFont.bodyMedium)
                        Text(VoiceprintService.modelIsDownloaded ? "正在使用本机 CAM++ 模型计算声纹并匹配历史记录" : "首次使用，正在下载本机 CAM++ 声纹模型（约 28 MB）…")
                            .font(AearFont.meta)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 6)

            case .done(let added, let relinked):
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(AearTheme.cerulean)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("声纹录入成功！")
                            .font(AearFont.bodySemibold)
                        Text("已为「\(speaker.name)」提取 \(added) 段声纹特征\(relinked > 0 ? "，并自动匹配更新了 \(relinked) 句历史录音" : "")。")
                            .font(AearFont.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AearTheme.ceruleanSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            case .failed(let message):
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(message)
                        .font(AearFont.callout)
                        .foregroundStyle(.orange)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            HStack {
                Spacer()
                switch phase {
                case .ready, .failed:
                    Button("取消") { cancelAndClose() }
                        .controlSize(.large)
                    Button {
                        startRecording()
                    } label: {
                        Label("开始录制（8 秒）", systemImage: "mic.fill")
                            .font(AearFont.calloutMedium)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(AearTheme.cerulean, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .buttonStyle(.plain)

                case .recording:
                    Button("取消") { cancelAndClose() }
                        .controlSize(.large)
                    Button {
                        finishRecording()
                    } label: {
                        Text(elapsed >= minimumSeconds ? "完成录入" : "请继续朗读…")
                            .font(AearFont.calloutMedium)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(
                                elapsed >= minimumSeconds ? AearTheme.coralAmber : Color.secondary.opacity(0.4),
                                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(elapsed < minimumSeconds)

                case .processing:
                    EmptyView()

                case .done:
                    Button {
                        dismiss()
                    } label: {
                        Text("完成")
                            .font(AearFont.calloutMedium)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 8)
                            .background(AearTheme.cerulean, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(24)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .onDisappear {
            cleanupRecording()
        }
    }

    private var samplePrompt: String {
        if speaker.isSelf {
            return selfPrompts[promptIndex % selfPrompts.count]
        }
        return "“请 \(speaker.name) 自然说几句话，比如介绍一下今天的天气、刚聊过的话题，或者随意朗读一段文字，大约八秒钟即可。”"
    }

    private func startRecording() {
        let auth = AVCaptureDevice.authorizationStatus(for: .audio)
        switch auth {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async {
                    if granted {
                        beginVoiceCapture()
                    } else {
                        phase = .failed("未获得麦克风权限，请在「系统设置 → 隐私与安全性 → 麦克风」中允许 A-ear。")
                    }
                }
            }
            return
        case .denied, .restricted:
            phase = .failed("未获得麦克风权限，请在「系统设置 → 隐私与安全性 → 麦克风」中允许 A-ear。")
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                NSWorkspace.shared.open(url)
            }
            return
        case .authorized:
            beginVoiceCapture()
        @unknown default:
            beginVoiceCapture()
        }
    }

    private func beginVoiceCapture() {
        wasMainRecording = recorder.wantsRecording
        if wasMainRecording {
            recorder.pauseByUser()
        }
        elapsed = 0
        levels = Array(repeating: 0.1, count: 18)
        let cap = VoiceEnrollmentRecorder()
        cap.onLevel = { dBFS in
            let norm = min(max((dBFS + 66) / 56, 0.08), 1.0)
            Task { @MainActor in
                var next = levels
                if next.count >= 18 { next.removeFirst() }
                next.append(norm)
                levels = next
            }
        }
        enrollmentRecorder = cap
        // Brief delay if main recorder just paused so CoreAudio releases the device cleanly.
        DispatchQueue.main.asyncAfter(deadline: .now() + (wasMainRecording ? 0.35 : 0.05)) {
            do {
                try cap.start(deviceUID: recorder.settings.inputDeviceUID)
                phase = .recording
                timer?.invalidate()
                timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
                    Task { @MainActor in
                        elapsed += 0.1
                        if elapsed >= targetSeconds {
                            finishRecording()
                        }
                    }
                }
            } catch {
                resumeMainIfNeeded()
                phase = .failed("无法启动麦克风：\(error.localizedDescription)")
            }
        }
    }

    private func finishRecording() {
        timer?.invalidate()
        timer = nil
        let samples = enrollmentRecorder.stopAndCollect()
        resumeMainIfNeeded()
        phase = .processing
        Task {
            do {
                let result = try await transcript.enrollVoice(
                    for: speaker,
                    samples: samples,
                    replaceExisting: hasExistingEnrollments && replaceExisting
                )
                phase = .done(samplesAdded: result.samplesAdded, relinked: result.relinked)
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    private func cancelAndClose() {
        cleanupRecording()
        dismiss()
    }

    private func cleanupRecording() {
        timer?.invalidate()
        timer = nil
        enrollmentRecorder.cancel()
        resumeMainIfNeeded()
    }

    private func resumeMainIfNeeded() {
        if wasMainRecording {
            wasMainRecording = false
            recorder.resumeByUser()
        }
    }
}
